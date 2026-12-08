# A strict block cache drops the memtables' charge

## What we saw

The block cache is 1 MB with `strict_capacity_limit`. The write buffer
manager has a 1 MB budget and charges memtable memory to the same cache
(dummy entries of 256 KB). We ran bc_strict_wbm.wl:

**1. A user scan holds blocks.** After a flush and a read of keys 0-2999,
`pin a 0 3000 10` keeps 300 iterators open. 614 KB of the cache is pinned.

**2. A write burst fills a memtable.** The manager asks the cache for more
dummy entries. They do not fit in a strict cache full of pinned blocks.
The insert fails, and the manager drops the error:

```
fill a 10000 16000   cache 870/1024 KB (pinned 870 KB)  wbm 1542/1024 KB (in cache 512 KB)
  CHECK FAIL CH8/BM4 memtables charged to cache: 1542 KB memtables, 512 KB charged
```

The cache thinks memtables use 512 KB. They use 1542 KB. Memory in all is
about 1.9 MB (358 KB of blocks plus 1542 KB of memtables), almost twice the
1 MB cap the user set.

## Reproducing it

```
ROCKSDB=~/rocksdb EXTRA_LIBS="-lz -lbz2" bash run.sh bc_strict_wbm.wl
```

## What it means

This is the TLC finding CH8 of BlockCache.tla and BM4 of WBM.tla, now on
real RocksDB. It is a RocksDB code issue that RocksDB already marks as a
TODO: "We absorb the error since WriteBufferManager is not able to handle
this failure properly"
([ReserveMemWithCache](https://github.com/facebook/rocksdb/blob/v11.13.2/memtable/write_buffer_manager.cc#L748-L766)).
The wiki is also underspecified. For compaction, the flush that follows
writes an L0 file while memory is already over the cap.

## The wiki issue

The wiki page [Write Buffer Manager](https://github.com/facebook/rocksdb/wiki/Write-Buffer-Manager)
says the cache "can track the size correctly for memtables and evict blocks
to make room if needed". The page [Block Cache](https://github.com/facebook/rocksdb/wiki/Block-Cache)
says a strict cache rejects inserts when pinned blocks fill it. Neither
says what happens when both are on: the memtable charge is rejected and
silently dropped, so memtables plus cache go over the single cap. Suggested
text: "With strict_capacity_limit, the write buffer manager's dummy entries
can be rejected when pinned blocks fill the cache. The memtable memory is
then not counted, and total memory can exceed the cache capacity." The
same page also says the dummy entries are 1 MB. In v11.13.2 they are 256 KB
([kSizeDummyEntry](https://github.com/facebook/rocksdb/blob/v11.13.2/cache/cache_reservation_manager.h#L206)).
