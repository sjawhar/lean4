#!/usr/bin/env bash
source ../common.sh

./clean.sh

# No lock file of Lake's is open in a process that Lake spawns during a build: neither the
# workspace's `.lake/build.lock` nor any other `*.lock` (a killed Lake's children must not keep a
# lock held). The child lists the files its descriptors refer to (Linux `/proc`).
if [ ! -d /proc/self/fd ]; then
  echo "SKIP: no /proc/self/fd"
  exit 0
fi
test_run build fds
cat fds.txt
# The listing saw the child's descriptors: at least its standard input, output and error
test_exp "$(grep -c . fds.txt)" -ge 3
test_cmd_fails grep -E '\.lock$' fds.txt
