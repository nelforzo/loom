# third_party/ysf — vendored YSF helpers

Copied unchanged from the local checkout `~/Developer/DroidStar` (GPL-2.0-or-later
file headers, which combine with this project's GPL-3.0 dependency):

| file | purpose |
|---|---|
| `YSFConvolution.*` | K=5 rate-1/2 convolutional encoder and Viterbi decoder (G4KLX) |
| `Golay24128.*` | Golay(24,12,8) encode/decode with tables |
| `CRCenc.*` | CCITT-16 CRC used by the FICH and DCH |
| `YSFFICH.*` | YSF frame-information channel encode/decode |

Only the local research harness uses these. They are not modified; any local
glue lives in `tools/ysf_dn.cpp`. Keeping them verbatim makes provenance and
later updates obvious, and avoids retyping the large Golay tables.

The interleave tables and whitening sequence used by the payload layer are
small and are copied into `tools/ysf_dn.cpp` with a comment pointing back here.
