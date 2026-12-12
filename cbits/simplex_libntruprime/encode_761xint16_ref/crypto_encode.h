#ifndef crypto_encode_h
#define crypto_encode_h

#define crypto_encode CRYPTO_NAMESPACE(encode)

#define crypto_encode_761xint16_STRBYTES 1522
#define crypto_encode_761xint16_ITEMS 761
#define crypto_encode_761xint16_ITEMBYTES 2
#define crypto_encode_STRBYTES 1522
#define crypto_encode_ITEMS 761
#define crypto_encode_ITEMBYTES 2

extern void crypto_encode(unsigned char *,const void *);

#endif
