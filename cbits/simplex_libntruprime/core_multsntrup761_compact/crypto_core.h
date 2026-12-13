#ifndef crypto_core_h
#define crypto_core_h

#define crypto_core CRYPTO_NAMESPACE(core)

#define crypto_core_multsntrup761_OUTPUTBYTES 1522
#define crypto_core_multsntrup761_INPUTBYTES 1522
#define crypto_core_multsntrup761_KEYBYTES 761
#define crypto_core_multsntrup761_CONSTBYTES 0
#define crypto_core_OUTPUTBYTES 1522
#define crypto_core_INPUTBYTES 1522
#define crypto_core_KEYBYTES 761
#define crypto_core_CONSTBYTES 0

extern void crypto_core(unsigned char *,const unsigned char *,const unsigned char *,const unsigned char *);

#endif
