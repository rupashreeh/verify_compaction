# A compaction's cache hits evict a hot block

## What we saw

The block cache holds 96 KB in one LRU list. Two files sit in the last
level: F1 with keys 0-1999 and F2 with keys 5000-6999. We ran
bc_compaction_evicts.wl:

**1. Users read 400 keys of F2, then the hot keys 0-199 of F1.** The cache
holds 81 KB. The LRU list, oldest first: F2's blocks, then the hot blocks
of F1. The hot block for k50 is in the cache.

**2. A new file with keys 5000-5399 is compacted with F2.** The compaction
reads with `fill_cache = false`, so it adds no blocks. But when a block of
F2 is already cached, the compaction's read is a hit, and on release the
block moves to the front of the LRU list. Afterwards F2 is deleted. Its
blocks stay in the cache, now newer than the hot blocks:

```
LRU, oldest first:   hot blocks of F1  |  dead blocks of F2 (moved up by the compaction)
```

**3. Users read 600 keys of the new file.** The cache must evict. It
evicts the oldest blocks, the hot ones, and keeps the dead ones:

```
incache a 50   cache 95/96 KB
  CHECK FAIL CH5 hot block kept: k000050 is no longer in the cache
```

Without the compaction (bc_compaction_evicts_control.wl), the same reads
evict F2's old blocks and keep k50. With `uncache_aggressiveness = 100`
(bc_compaction_evicts_uncache.wl), RocksDB erases the dead blocks when F2
is deleted, and k50 stays. Turning off the high-priority pool changes
nothing.

## Reproducing it

```
ROCKSDB=~/rocksdb EXTRA_LIBS="-lz -lbz2" bash run.sh bc_compaction_evicts*.wl
```

## What it means

This is the CH5 concern of BlockCache.tla, on real RocksDB, in a form TLC
did not show: the harm comes from blocks of files that compaction is about
to delete. The wiki is underspecified (gaps d and g of blockcache.md).
RocksDB works as designed: compaction sets `fill_cache = false`
([compaction_job.cc](https://github.com/facebook/rocksdb/blob/v11.13.2/db/compaction/compaction_job.cc#L1502)),
which only stops inserts. Lookups still happen, and a hit goes back to the
front of the LRU list on release
([LRUCacheShard::Release](https://github.com/facebook/rocksdb/blob/v11.13.2/cache/lru_cache.cc#L472-L500)).
The blocks of the deleted input file then stay until they are evicted,
unless `uncache_aggressiveness` is set, and it is 0 by default
([options.h](https://github.com/facebook/rocksdb/blob/v11.13.2/include/rocksdb/options.h#L369-L402)).
So every compaction can push the users' hot blocks out with blocks nobody
can read again.

## The wiki issue

The wiki page [Block Cache](https://github.com/facebook/rocksdb/wiki/Block-Cache)
never says how compaction uses the cache. A reader expects compaction to
leave the cache alone. Suggested text: "Compaction reads with
fill_cache = false, so it does not insert blocks. It still looks blocks up,
and a hit moves the block to the front of the LRU list. Blocks of files
that compaction deletes stay in the cache until evicted, unless
uncache_aggressiveness is set, so they can evict hot blocks of live files."
