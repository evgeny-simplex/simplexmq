{-# LANGUAGE ForeignFunctionInterface #-}

module Simplex.Messaging.Crypto.SNTRUP761.Bindings.FFI
  ( c_sntrup761_keypair,
    c_sntrup761_enc,
    c_sntrup761_dec,
    c_simplex_sntrup761_keypair,
    c_simplex_sntrup761_enc,
    c_simplex_sntrup761_dec,
    c_simplex_libntruprime_keypair,
    c_simplex_libntruprime_enc,
    c_simplex_libntruprime_dec,
  ) where

import Foreign
import Foreign.C
import Simplex.Messaging.Crypto.SNTRUP761.Bindings.RNG (RNGContext, RNGFunc)

-- int sntrup761_keypair (uint8_t *pk, uint8_t *sk, void *random_ctx, sntrup761_random_func *random);
foreign import ccall "sntrup761_keypair"
  c_sntrup761_keypair :: Ptr Word8 -> Ptr Word8 -> Ptr RNGContext -> FunPtr RNGFunc -> IO CInt

-- void sntrup761_enc (uint8_t *c, uint8_t *k, const uint8_t *pk, void *random_ctx, sntrup761_random_func *random);
foreign import ccall "sntrup761_enc"
  c_sntrup761_enc :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Ptr RNGContext -> FunPtr RNGFunc -> IO ()

-- void sntrup761_dec (uint8_t *k, const uint8_t *c, const uint8_t *sk);
foreign import ccall "sntrup761_dec"
  c_sntrup761_dec :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> IO ()

foreign import ccall "simplex_sntrup761_keypair"
  c_simplex_sntrup761_keypair :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> IO CInt

foreign import ccall "simplex_sntrup761_enc"
  c_simplex_sntrup761_enc :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> IO ()

foreign import ccall "simplex_sntrup761_dec"
  c_simplex_sntrup761_dec :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> IO ()

foreign import ccall "simplex_libntruprime_keypair"
  c_simplex_libntruprime_keypair :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> IO CInt

foreign import ccall "simplex_libntruprime_enc"
  c_simplex_libntruprime_enc :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> IO ()

foreign import ccall "simplex_libntruprime_dec"
  c_simplex_libntruprime_dec :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> IO ()
