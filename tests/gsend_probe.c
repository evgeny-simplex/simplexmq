#include "Rts.h"
#include <stdio.h>

static const char *s(const char *p)
{
  return p ? p : "";
}

HsInt gsend_ipe_describe(StgWord addr, char *buf, HsInt len)
{
  const StgInfoTable *itbl = (const StgInfoTable *)addr;
  InfoProvEnt ipe;
  bool found = false;
#if defined(TABLES_NEXT_TO_CODE)
  found = lookupIPE(itbl + 1, &ipe);
#endif
  if (!found) found = lookupIPE(itbl, &ipe);
  if (found) {
    snprintf(buf, (size_t)len, "%s|%s|%s:%s|%u|%s", s(ipe.prov.label), s(ipe.prov.module), s(ipe.prov.src_file),
             s(ipe.prov.src_span), (unsigned)ipe.prov.closure_desc, s(ipe.prov.ty_desc));
    return 1;
  }
  switch (itbl->type) {
  case CONSTR:
  case CONSTR_1_0:
  case CONSTR_0_1:
  case CONSTR_2_0:
  case CONSTR_1_1:
  case CONSTR_0_2:
  case CONSTR_NOCAF:
    snprintf(buf, (size_t)len, "con %s||:|%u|", GET_CON_DESC(itbl_to_con_itbl(itbl)), (unsigned)itbl->type);
    break;
  default:
    snprintf(buf, (size_t)len, "type %u||:|%u|", (unsigned)itbl->type, (unsigned)itbl->type);
    break;
  }
  return 0;
}
