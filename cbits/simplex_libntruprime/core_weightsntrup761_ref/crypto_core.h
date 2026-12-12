#ifndef crypto_core_h
#define crypto_core_h

#define crypto_core CRYPTO_NAMESPACE(core)

#define crypto_core_weightsntrup761_OUTPUTBYTES 2
#define crypto_core_weightsntrup761_INPUTBYTES 761
#define crypto_core_weightsntrup761_KEYBYTES 0
#define crypto_core_weightsntrup761_CONSTBYTES 0
#define crypto_core_OUTPUTBYTES 2
#define crypto_core_INPUTBYTES 761
#define crypto_core_KEYBYTES 0
#define crypto_core_CONSTBYTES 0

extern void crypto_core(unsigned char *,const unsigned char *,const unsigned char *,const unsigned char *);

#endif
