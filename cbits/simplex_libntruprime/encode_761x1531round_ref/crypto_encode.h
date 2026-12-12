#ifndef crypto_encode_h
#define crypto_encode_h

#define crypto_encode CRYPTO_NAMESPACE(encode)

#define crypto_encode_761x1531round_STRBYTES 1007
#define crypto_encode_761x1531round_ITEMS 761
#define crypto_encode_761x1531round_ITEMBYTES 2
#define crypto_encode_STRBYTES 1007
#define crypto_encode_ITEMS 761
#define crypto_encode_ITEMBYTES 2

extern void crypto_encode(unsigned char *,const void *);

#endif
