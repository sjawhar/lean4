#!/usr/bin/env bash
source  ../common.sh

INIT_REQ=$'Content-Length: 46\r\n\r\n{"jsonrpc":"2.0","method":"initialize","id":1}'
INITD_NOT=$'Content-Length: 40\r\n\r\n{"jsonrpc":"2.0","method":"initialized"}'
OPEN_REQ=$'Content-Length: 145\r\n\r\n{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file://Test.lean","languageId":"lean4","version":0,"text":""}}}'
SD_REQ=$'Content-Length: 44\r\n\r\n{"jsonrpc":"2.0","method":"shutdown","id":2}'
EXIT_NOT=$'Content-Length: 33\r\n\r\n{"jsonrpc":"2.0","method":"exit"}'

./clean.sh
echo "does not compile" > lakefile.lean

# ---
# Test that `lake serve` works even if `lakefile.lean` does not compile
# See https://github.com/leanprover/lake/issues/49
# ---

echo "# TEST 49"
MSGS="$INIT_REQ$INITD_NOT$SD_REQ$EXIT_NOT"
echo -n "$MSGS" | $LAKE serve > serve.log
echo "Test passed"

# ---
# Test that `lake setup-file` retains the error from `lake serve`
# See https://github.com/leanprover/lake/issues/116
# ---

echo "# TEST 116"

# Test that `lake setup-file` produces the error from `LAKE_INVALID_CONFIG`
(LAKE_INVALID_CONFIG=$'foo\n' $LAKE setup-file ./Irrelevant.lean 2>&1 && exit 1 || true) | grep --color foo

# Test that `lake serve` produces the `Failed to configure` message.
MSGS="$INIT_REQ$INITD_NOT$OPEN_REQ"
grep -q "Failed to configure the Lake workspace" <(set +e; (echo -n "$MSGS" && $TAIL --pid=$$ -f /dev/null) | timeout 30s $LAKE serve | tee serve.log)

echo "Test passed"

# ---
# Test that the root package's `serverLake` is the server's `LAKE`, and that
# the server's `LEAN_PATH` then holds no build directory of the workspace
# ---

echo "# TEST serverLake"
rm -f lakefile.lean
cat > lakefile.toml <<'EOF'
name = "test"
serverLake = "fake-lake.sh"
EOF
cat > fake-lake.sh <<'EOF'
#!/usr/bin/env bash
echo "$* LEAN_PATH=$LEAN_PATH" > fake-lake.log
echo "fake-lake ran" >&2
exit 1
EOF
chmod +x fake-lake.sh
grep -q "fake-lake ran" <(set +e; (echo -n "$MSGS" && $TAIL --pid=$$ -f /dev/null) | timeout 30s $LAKE serve | tee serve.log)
grep -q '^setup-file .* LEAN_PATH=' fake-lake.log
# The control: `lake env` (the server's environment without `serverLake`) has the build directory.
$LAKE env printenv LEAN_PATH | grep -q '\.lake/build/lib/lean'
if grep -q '\.lake/build/lib/lean' fake-lake.log; then
  echo "The server's LEAN_PATH holds the workspace's build directory:"; cat fake-lake.log; exit 1
fi

echo "Test passed"
