# Test data for test_reclient_check.py (StoreNamingTest)

The first 200 bytes of real usage-store blobs; `store_modules` reads only a blob's head.

- `store-c986b7c9-mixed/`: every blob of the usage store in the bundle-7b mixed arm on head c986b7c9
  (evidence `41e1b42b10436a9caf591f241b3590fe20076809d8fb3d2ebe622aa866356079-bundle7b-trial-c986b7c9-mixed.tar.gz`,
  `s4/arm.FnWHDadY/phase2/service/lake-cache/usage/`). It holds 4 QTRC and 4 QCTB records (Leaf0, Leaf6, Leaf7,
  ReadsEnv) beside output blobs whose text names Fix.* symbols.
- `root-fix/`: the root module Fix's QTRC (`v1/cas/4c099f50…`) and QCTB (`v1/cas/4a16349e…`) from the pinned build 1 of
  the bundle-7b keep arm on c986b7c9 (evidence `9b0b77eb…-bundle7b-trial-c986b7c9-keep.tar.gz`,
  `s4/arm.1VapH4LU/phase2/build1/lake-cache/usage/`). They are what a recorded unpinned compile of Fix would leave.
