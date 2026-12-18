#include "Rts.h"
#include <stdint.h>
#include <stdlib.h>

enum {
  PA_GCS,
  PA_SMALL_BLOCKS,
  PA_SMALL_FILLED,
  PA_SMALL_ARRAYS,
  PA_SMALL_PAYLOAD,
  PA_SMALL_UNPARSED,
  PA_LARGE_PINNED,
  PA_LARGE_PINNED_FILLED,
  PA_LARGE_PINNED_BLOCKS,
  PA_LARGE_ARR_WORDS,
  PA_LARGE_ARR_WORDS_FILLED,
  PA_LARGE_ARR_WORDS_BLOCKS,
  PA_LARGE_OTHER,
  PA_LARGE_OTHER_FILLED,
  PA_LARGE_OTHER_BLOCKS,
  PA_ALLOCATED_BYTES,
  PA_DUPLICATES,
  PA_COUNT
};

typedef struct {
  bdescr **seen;
  uint64_t n;
  uint64_t cap;
} Seen;

static void seen_add(Seen *s, bdescr *bd)
{
  if (s->n == s->cap) {
    s->cap = s->cap ? 2 * s->cap : 65536;
    s->seen = realloc(s->seen, s->cap * sizeof(bdescr *));
  }
  s->seen[s->n++] = bd;
}

static void collect(void *user, bdescr *head)
{
  Seen *s = user;
  for (bdescr *bd = head; bd != NULL; bd = bd->link) {
    if ((bd->flags & BF_LARGE) && !(bd->flags & BF_COMPACT)) seen_add(s, bd);
  }
}

static int cmp_bd(const void *a, const void *b)
{
  uintptr_t x = (uintptr_t)*(bdescr *const *)a, y = (uintptr_t)*(bdescr *const *)b;
  return x < y ? -1 : x > y;
}

static void count_pinned(uint64_t *out, bdescr *bd)
{
  StgPtr p = bd->start;
  StgPtr end = bd->free;
  uint64_t arrays = 0, payload = 0;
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
    payload += ((StgArrBytes *)p)->bytes;
    p += size_w;
  }
  uint64_t filled = (uint64_t)(end - bd->start) * sizeof(W_);
  if (bd->blocks > 1 || (arrays == 1 && first_w >= LARGE_OBJECT_THRESHOLD / sizeof(W_))) {
    out[PA_LARGE_PINNED]++;
    out[PA_LARGE_PINNED_FILLED] += filled;
    out[PA_LARGE_PINNED_BLOCKS] += bd->blocks;
    return;
  }
  out[PA_SMALL_BLOCKS]++;
  out[PA_SMALL_FILLED] += filled;
  out[PA_SMALL_ARRAYS] += arrays;
  out[PA_SMALL_PAYLOAD] += payload;
  if (!parsed) out[PA_SMALL_UNPARSED]++;
}

static void count_large(uint64_t *out, bdescr *bd)
{
  uint64_t filled = (uint64_t)(bd->free - bd->start) * sizeof(W_);
  if (get_itbl((StgClosure *)bd->start)->type == ARR_WORDS) {
    out[PA_LARGE_ARR_WORDS]++;
    out[PA_LARGE_ARR_WORDS_FILLED] += filled;
    out[PA_LARGE_ARR_WORDS_BLOCKS] += bd->blocks;
  } else {
    out[PA_LARGE_OTHER]++;
    out[PA_LARGE_OTHER_FILLED] += filled;
    out[PA_LARGE_OTHER_BLOCKS] += bd->blocks;
  }
}

HsInt pinned_alloc_census(uint64_t *out)
{
  for (int i = 0; i < PA_COUNT; i++) out[i] = 0;
  RTSStats st;
  getRTSStats(&st);
  out[PA_GCS] = st.gcs;
  out[PA_ALLOCATED_BYTES] = st.allocated_bytes;
  Seen s = {NULL, 0, 0};
  listAllBlocks(collect, &s);
  qsort(s.seen, s.n, sizeof(bdescr *), cmp_bd);
  bdescr *prev = NULL;
  for (uint64_t i = 0; i < s.n; i++) {
    bdescr *bd = s.seen[i];
    if (bd == prev) {
      out[PA_DUPLICATES]++;
      continue;
    }
    prev = bd;
    if (bd->flags & BF_PINNED) count_pinned(out, bd);
    else count_large(out, bd);
  }
  free(s.seen);
  return PA_COUNT;
}
