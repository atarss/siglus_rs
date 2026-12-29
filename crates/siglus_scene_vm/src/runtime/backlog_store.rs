use std::collections::HashMap;

use anyhow::{Result, anyhow};

use crate::original_save::OriginalLocalSaveEnvelope;
use crate::runtime::LocalSaveSnapshot;

/// Minimum stream payload size eligible for in-memory LZ4 block compression.
/// Small synthetic/test payloads stay uncompressed to avoid framing overhead.
const MIN_COMPRESS_BYTES: usize = 16 * 1024;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct BacklogSaveMemoryStats {
    pub entries: usize,
    pub compressed_entries: usize,
    pub raw_entries: usize,
    pub resident_bytes: usize,
    pub uncompressed_bytes: usize,
}

#[derive(Debug, Clone)]
enum StreamPayload {
    Raw(Vec<u8>),
    Lz4 { compressed: Vec<u8>, raw_len: usize },
}

impl StreamPayload {
    fn from_raw(bytes: Vec<u8>) -> Self {
        let raw_len = bytes.len();
        if raw_len >= MIN_COMPRESS_BYTES {
            let compressed = lz4_flex::block::compress(&bytes);
            if compressed.len() < raw_len {
                return Self::Lz4 {
                    compressed,
                    raw_len,
                };
            }
        }
        Self::Raw(bytes)
    }

    fn to_raw(&self) -> Result<Vec<u8>> {
        match self {
            Self::Raw(bytes) => Ok(bytes.clone()),
            Self::Lz4 {
                compressed,
                raw_len,
            } => lz4_flex::block::decompress(compressed, *raw_len)
                .map_err(|err| anyhow!("decompress backlog snapshot lz4: {err}")),
        }
    }

    fn resident_bytes(&self) -> usize {
        match self {
            Self::Raw(bytes) => bytes.len(),
            Self::Lz4 { compressed, .. } => compressed.len(),
        }
    }

    fn uncompressed_bytes(&self) -> usize {
        match self {
            Self::Raw(bytes) => bytes.len(),
            Self::Lz4 { raw_len, .. } => *raw_len,
        }
    }

    fn is_compressed(&self) -> bool {
        matches!(self, Self::Lz4 { .. })
    }

    fn is_empty(&self) -> bool {
        self.uncompressed_bytes() == 0
    }
}

#[derive(Debug, Clone)]
struct SelStreamNode {
    stream: StreamPayload,
    children: Vec<SelStreamNode>,
}

impl SelStreamNode {
    fn extract_all(sels: &mut [OriginalLocalSaveEnvelope]) -> Vec<Self> {
        sels.iter_mut()
            .map(|sel| Self {
                stream: StreamPayload::from_raw(std::mem::take(&mut sel.local_stream)),
                children: Self::extract_all(&mut sel.sel_saves),
            })
            .collect()
    }

    fn restore_all(sels: &mut [OriginalLocalSaveEnvelope], nodes: &[Self]) -> Result<()> {
        for (sel, node) in sels.iter_mut().zip(nodes) {
            sel.local_stream = node.stream.to_raw()?;
            Self::restore_all(&mut sel.sel_saves, &node.children)?;
        }
        Ok(())
    }

    fn resident_bytes(&self) -> usize {
        self.stream.resident_bytes()
            + self
                .children
                .iter()
                .map(Self::resident_bytes)
                .sum::<usize>()
    }

    fn uncompressed_bytes(&self) -> usize {
        self.stream.uncompressed_bytes()
            + self
                .children
                .iter()
                .map(Self::uncompressed_bytes)
                .sum::<usize>()
    }
}

#[derive(Debug, Clone)]
struct BacklogSaveEntry {
    meta: LocalSaveSnapshot,
    main_stream: StreamPayload,
    sel_streams: Vec<SelStreamNode>,
}

impl BacklogSaveEntry {
    fn from_snapshot(mut snapshot: LocalSaveSnapshot) -> Self {
        let main_stream = StreamPayload::from_raw(std::mem::take(&mut snapshot.local_stream));
        let sel_streams = SelStreamNode::extract_all(&mut snapshot.sel_saves);
        Self {
            meta: snapshot,
            main_stream,
            sel_streams,
        }
    }

    fn to_snapshot(&self) -> Result<LocalSaveSnapshot> {
        let mut snapshot = self.meta.clone();
        snapshot.local_stream = self.main_stream.to_raw()?;
        SelStreamNode::restore_all(&mut snapshot.sel_saves, &self.sel_streams)?;
        Ok(snapshot)
    }

    fn extra_ex_bytes(sels: &[OriginalLocalSaveEnvelope]) -> usize {
        sels.iter()
            .map(|s| s.local_ex_stream.len() + Self::extra_ex_bytes(&s.sel_saves))
            .sum()
    }

    fn resident_bytes(&self) -> usize {
        let ex_bytes = self.meta.local_ex_stream.len() + Self::extra_ex_bytes(&self.meta.sel_saves);
        self.main_stream.resident_bytes()
            + self
                .sel_streams
                .iter()
                .map(SelStreamNode::resident_bytes)
                .sum::<usize>()
            + ex_bytes
    }

    fn uncompressed_bytes(&self) -> usize {
        let ex_bytes = self.meta.local_ex_stream.len() + Self::extra_ex_bytes(&self.meta.sel_saves);
        self.main_stream.uncompressed_bytes()
            + self
                .sel_streams
                .iter()
                .map(SelStreamNode::uncompressed_bytes)
                .sum::<usize>()
            + ex_bytes
    }
}

/// Session-scoped store of in-memory backlog jump snapshots (`Gp_backlog_save`).
///
/// Snapshot `local_stream` buffers are compressed inline with fast LZ4 block
/// compression when inserted (freeing the large raw buffer while still hot in
/// CPU cache) and decompressed transparently when jumping from the backlog.
#[derive(Debug, Default)]
pub(crate) struct BacklogSaveStore {
    entries: HashMap<[u16; 7], BacklogSaveEntry>,
}

impl BacklogSaveStore {
    pub(crate) fn len(&self) -> usize {
        self.entries.len()
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub(crate) fn contains_key(&self, tid: &[u16; 7]) -> bool {
        self.entries.contains_key(tid)
    }

    pub(crate) fn insert(&mut self, tid: [u16; 7], snapshot: LocalSaveSnapshot) {
        self.entries
            .insert(tid, BacklogSaveEntry::from_snapshot(snapshot));
    }

    /// Mirrors `std::map::insert`: keeps the first snapshot stored for `tid`.
    pub(crate) fn insert_if_absent(
        &mut self,
        tid: [u16; 7],
        make_snapshot: impl FnOnce() -> LocalSaveSnapshot,
    ) {
        self.entries
            .entry(tid)
            .or_insert_with(|| BacklogSaveEntry::from_snapshot(make_snapshot()));
    }

    pub(crate) fn get_snapshot(&self, tid: &[u16; 7]) -> Result<Option<LocalSaveSnapshot>> {
        self.entries
            .get(tid)
            .map(BacklogSaveEntry::to_snapshot)
            .transpose()
    }

    pub(crate) fn retain<F>(&mut self, mut keep: F)
    where
        F: FnMut(&[u16; 7]) -> bool,
    {
        self.entries.retain(|tid, _| keep(tid));
    }

    pub(crate) fn debug_memory_stats(&self) -> BacklogSaveMemoryStats {
        let mut stats = BacklogSaveMemoryStats {
            entries: self.entries.len(),
            ..BacklogSaveMemoryStats::default()
        };
        for entry in self.entries.values() {
            if entry.main_stream.is_compressed() {
                stats.compressed_entries += 1;
            } else if !entry.main_stream.is_empty() {
                stats.raw_entries += 1;
            }
            stats.resident_bytes = stats.resident_bytes.saturating_add(entry.resident_bytes());
            stats.uncompressed_bytes = stats
                .uncompressed_bytes
                .saturating_add(entry.uncompressed_bytes());
        }
        stats
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn large_backlog_snapshot_and_nested_sel_saves_compress_inline_and_restore_byte_for_byte() {
        let mut store = BacklogSaveStore::default();
        let tid = [2026, 12, 29, 12, 0, 0, 1];
        let mut raw = vec![0u8; 256 * 1024];
        for (i, b) in raw.iter_mut().enumerate() {
            *b = if i % 44 == 4 {
                0xff
            } else {
                (i % 7 == 0) as u8
            };
        }
        let nested_raw = vec![0x42u8; 64 * 1024];
        let snap = LocalSaveSnapshot {
            save_id: tid,
            save_scene_title: "Chapter 1".into(),
            local_stream: raw.clone(),
            sel_saves: vec![OriginalLocalSaveEnvelope {
                save_id: [2026, 12, 29, 11, 59, 0, 0],
                append_dir: String::new(),
                append_name: String::new(),
                title: "Choice".into(),
                message: String::new(),
                full_message: String::new(),
                local_stream: nested_raw.clone(),
                local_ex_stream: Vec::new(),
                sel_saves: Vec::new(),
            }],
            ..Default::default()
        };
        store.insert(tid, snap);

        let stats = store.debug_memory_stats();
        assert_eq!(stats.compressed_entries, 1);
        assert_eq!(stats.uncompressed_bytes, raw.len() + nested_raw.len());
        assert!(stats.resident_bytes < (raw.len() + nested_raw.len()) / 8);

        let restored = store.get_snapshot(&tid).expect("inflate").expect("present");
        assert_eq!(restored.save_id, tid);
        assert_eq!(restored.save_scene_title, "Chapter 1");
        assert_eq!(restored.local_stream, raw);
        assert_eq!(restored.sel_saves.len(), 1);
        assert_eq!(restored.sel_saves[0].title, "Choice");
        assert_eq!(restored.sel_saves[0].local_stream, nested_raw);
    }

    #[test]
    fn insert_if_absent_preserves_first_snapshot_for_shared_tid() {
        let mut store = BacklogSaveStore::default();
        let tid = [2026, 12, 29, 12, 0, 0, 2];
        store.insert_if_absent(tid, || LocalSaveSnapshot {
            save_id: tid,
            local_stream: vec![1, 2, 3],
            ..Default::default()
        });
        store.insert_if_absent(tid, || LocalSaveSnapshot {
            save_id: tid,
            local_stream: vec![9, 9, 9],
            ..Default::default()
        });
        assert_eq!(
            store.get_snapshot(&tid).unwrap().unwrap().local_stream,
            vec![1, 2, 3]
        );
    }
}
