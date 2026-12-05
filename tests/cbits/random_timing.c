#include "sntrup761.h"

void simplex_previous_keypair_random(void *random_ctx, sntrup761_random_func *random) {
  uint8_t c[4];
  uint8_t rho[191];
  for (int i = 0; i < 2 * 761; i++) random(random_ctx, 4, c);
  random(random_ctx, 191, rho);
}

void simplex_previous_enc_random(void *random_ctx, sntrup761_random_func *random) {
  uint8_t c[4];
  for (int i = 0; i < 761; i++) random(random_ctx, 4, c);
}

void simplex_ignore_random(const uint8_t *random) {}
