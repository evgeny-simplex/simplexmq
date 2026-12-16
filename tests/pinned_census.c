#include "Rts.h"
#include <stdint.h>
#include <string.h>

enum {
  PC_SMALL_BLOCKS,
  PC_SMALL_FILLED,
  PC_SMALL_ARRAYS,
  PC_SMALL_ARRAY_BYTES,
  PC_SMALL_UNPARSED,
  PC_PINNED_LARGE,
  PC_PINNED_LARGE_BLOCKS,
  PC_LARGE_ARR_WORDS,
  PC_LARGE_ARR_WORDS_BLOCKS,
  PC_LARGE_STACK,
  PC_LARGE_STACK_BLOCKS,
  PC_LARGE_OTHER,
  PC_LARGE_OTHER_BLOCKS,
  PC_GCS,
  PC_MAJOR_GCS,
  PC_GC_GEN,
  PC_LIVE_BYTES,
  PC_LARGE_OBJECTS_BYTES,
  PC_MEM_IN_USE_BYTES,
  PC_BLOCK_FRAGMENTATION_BYTES,
  PC_MAX_MEM_IN_USE_BYTES,
  PC_MAX_LIVE_BYTES,
  PC_GENERATIONS,
  PC_NONMOVING,
  PC_RECORDED_BLOCKS,
  PC_STATS_COUNT
};

typedef struct {
  uint64_t *stats;
  uint64_t *blocks;
  uint64_t max_blocks;
} PinnedCensus;

static void census_pinned_block(PinnedCensus *c, bdescr *bd)
{
  StgPtr p = bd->start;
  StgPtr end = bd->free;
  uint64_t arrays = 0, array_bytes = 0;
  W_ first_w = 0;
  int parsed = 1;
  while (p < end) {
    if (*p == 0) {
      p++;
      continue;
    }
    if (((StgClosure *)p)->header.info != &stg_ARR_WORDS_info) {
      parsed = 0;
      break;
    }
    W_ size_w = sizeofW(StgArrBytes) + ROUNDUP_BYTES_TO_WDS(((StgArrBytes *)p)->bytes);
    if (arrays == 0) first_w = size_w;
    arrays++;
    array_bytes += size_w * sizeof(W_);
    p += size_w;
  }
  if (bd->blocks > 1 || (arrays == 1 && first_w >= LARGE_OBJECT_THRESHOLD / sizeof(W_))) {
    c->stats[PC_PINNED_LARGE]++;
    c->stats[PC_PINNED_LARGE_BLOCKS] += bd->blocks;
    return;
  }
  uint64_t filled = (uint64_t)(end - bd->start) * sizeof(W_);
  c->stats[PC_SMALL_BLOCKS]++;
  c->stats[PC_SMALL_FILLED] += filled;
  c->stats[PC_SMALL_ARRAYS] += arrays;
  c->stats[PC_SMALL_ARRAY_BYTES] += array_bytes;
  if (!parsed) c->stats[PC_SMALL_UNPARSED]++;
  uint64_t n = c->stats[PC_RECORDED_BLOCKS];
  if (n < c->max_blocks) {
    c->blocks[3 * n] = (uint64_t)(uintptr_t)bd->start;
    c->blocks[3 * n + 1] = filled;
    c->blocks[3 * n + 2] = parsed ? arrays : UINT64_MAX;
    c->stats[PC_RECORDED_BLOCKS] = n + 1;
  }
}

static void census_large_object(PinnedCensus *c, bdescr *bd)
{
  StgClosure *p = (StgClosure *)bd->start;
  switch (get_itbl(p)->type) {
  case ARR_WORDS:
    c->stats[PC_LARGE_ARR_WORDS]++;
    c->stats[PC_LARGE_ARR_WORDS_BLOCKS] += bd->blocks;
    break;
  case STACK:
    c->stats[PC_LARGE_STACK]++;
    c->stats[PC_LARGE_STACK_BLOCKS] += bd->blocks;
    break;
  default:
    c->stats[PC_LARGE_OTHER]++;
    c->stats[PC_LARGE_OTHER_BLOCKS] += bd->blocks;
    break;
  }
}

static void census_list(void *user, bdescr *head)
{
  PinnedCensus *c = user;
  for (bdescr *bd = head; bd != NULL && (bd->flags & BF_LARGE) && !(bd->flags & BF_COMPACT); bd = bd->link) {
    if (bd->flags & BF_PINNED) {
      census_pinned_block(c, bd);
    } else {
      census_large_object(c, bd);
    }
  }
}

HsInt pinned_block_sample(uint64_t block_start, uint64_t *out, HsInt max_arrays)
{
  bdescr *bd = Bdescr((StgPtr)(uintptr_t)block_start);
  if ((StgPtr)(uintptr_t)block_start != bd->start || !(bd->flags & BF_PINNED)) return -1;
  StgPtr p = bd->start;
  HsInt n = 0;
  while (p < bd->free && n < max_arrays) {
    if (*p == 0) {
      p++;
      continue;
    }
    if (((StgClosure *)p)->header.info != &stg_ARR_WORDS_info) break;
    StgArrBytes *a = (StgArrBytes *)p;
    uint64_t head[2] = {0, 0};
    memcpy(head, a->payload, a->bytes < 16 ? a->bytes : 16);
    out[3 * n] = a->bytes;
    out[3 * n + 1] = head[0];
    out[3 * n + 2] = head[1];
    n++;
    p += sizeofW(StgArrBytes) + ROUNDUP_BYTES_TO_WDS(a->bytes);
  }
  return n;
}

HsInt pinned_census_last_gc_major(void)
{
  RTSStats s;
  getRTSStats(&s);
  return s.gc.gen + 1 == RtsFlags.GcFlags.generations;
}

HsInt pinned_census(uint64_t *stats, uint64_t *blocks, HsInt max_blocks)
{
  PinnedCensus c = {stats, blocks, (uint64_t)max_blocks};
  for (int i = 0; i < PC_STATS_COUNT; i++) stats[i] = 0;
  RTSStats s;
  getRTSStats(&s);
  stats[PC_GCS] = s.gcs;
  stats[PC_MAJOR_GCS] = s.major_gcs;
  stats[PC_GC_GEN] = s.gc.gen;
  stats[PC_LIVE_BYTES] = s.gc.live_bytes;
  stats[PC_LARGE_OBJECTS_BYTES] = s.gc.large_objects_bytes;
  stats[PC_MEM_IN_USE_BYTES] = s.gc.mem_in_use_bytes;
  stats[PC_BLOCK_FRAGMENTATION_BYTES] = s.gc.block_fragmentation_bytes;
  stats[PC_MAX_MEM_IN_USE_BYTES] = s.max_mem_in_use_bytes;
  stats[PC_MAX_LIVE_BYTES] = s.max_live_bytes;
  stats[PC_GENERATIONS] = RtsFlags.GcFlags.generations;
  stats[PC_NONMOVING] = RtsFlags.GcFlags.useNonmoving;
  listAllBlocks(census_list, &c);
  return PC_STATS_COUNT;
}
