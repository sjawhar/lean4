package fixtureloopback

import (
	"encoding/json"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/bazelbuild/remote-apis-sdks/go/pkg/digest"
	repb "github.com/bazelbuild/remote-apis/build/bazel/remote/execution/v2"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

func TestExecutedHashActionAccounting(t *testing.T) {
	c := startCachePolicyCase(t)
	calls := observeNativeRoute(c, nil)
	newTree := func() string {
		return writeCacheTestTree(t, lazyCorePackage, map[string]string{
			"P/A.lean": lazyCoreChain["P/A.lean"],
			"P/B.lean": lazyCoreChain["P/B.lean"],
		})
	}
	build := func(root, lazy, log string) string {
		t.Helper()
		env := append(slices.Clone(lazyCoreService), "LAKE_REMOTE_EXEC_LAZY="+lazy, "LAKE_REMOTE_EXEC_LOG="+log)
		out, err := c.run(t, root, true, env, "build", "+P.A:elabArts", "+P.B:elabArts")
		if err != nil {
			t.Fatalf("build (lazy=%s): %v\n%s", lazy, err, out)
		}
		return out
	}
	isHash := func(call nativeRouteCall) bool {
		args := call.command.GetArguments()
		return len(args) > 3 && args[1] == "--run" && args[2] == "lakehash.lean"
	}
	control := build(newTree(), "0", filepath.Join(t.TempDir(), "eager.jsonl"))
	if c.compiles.Load() != 2 || slices.ContainsFunc(calls(), isHash) ||
		!strings.Contains(control, "other actions: 0 cached, 0 executed, 0 local") {
		t.Fatalf("eager seed must execute two ordinary compiler actions, and no hash action\n%s", control)
	}

	before := len(calls())
	c.cache = filepath.Join(t.TempDir(), "cache")
	log := filepath.Join(t.TempDir(), "lake.jsonl")
	out := build(newTree(), "1", log)
	if c.compiles.Load() != 2 {
		t.Fatalf("held build compiled more modules instead of restoring seeded compiler results\n%s", out)
	}
	worker := map[string]string{}
	for _, call := range calls()[before:] {
		if nativeRouteProbe(call.command) {
			continue
		}
		if !isHash(call) || call.reply.GetCachedResult() || call.reply.GetResult() == nil ||
			call.reply.GetResult().GetExitCode() != 0 {
			t.Fatalf("unexpected worker execution: %s %v %v", call.id, call.command.GetArguments(), call.reply)
		}
		var target string
		for _, name := range []string{"A", "B"} {
			file := "/P/" + name + ".olean"
			if slices.ContainsFunc(call.command.GetArguments()[3:], func(arg string) bool { return strings.HasSuffix(arg, file) }) {
				target = "P." + name + ":hashes"
			}
		}
		if target == "" || worker[target] != "" {
			t.Fatalf("unidentified or duplicate hash action: %s %v", call.id, call.command.GetArguments())
		}
		worker[target] = call.id.String()
	}
	if len(worker) != 2 {
		t.Fatalf("the worker must execute both hash actions: %v\n%s", worker, out)
	}
	rows := nativeRouteLog(t, log)
	for _, target := range []string{"P.A", "P.B"} {
		if rows[target].Result != "cached" {
			t.Fatalf("%s must be a service cache hit: %+v\n%s", target, rows[target], out)
		}
	}
	tail := regexp.MustCompile(`(?m)^lake: remote: .*; other actions: [0-9]+ cached, ([0-9]+) executed, [0-9]+ local$`).FindStringSubmatch(out)
	if len(tail) != 2 {
		t.Fatalf("no canonical Lake summary\n%s", out)
	}
	count, err := strconv.Atoi(tail[1])
	integrityOK(t, err)
	logged := map[string]string{}
	allRows := nativeRouteLogRows(t, log)
	for _, row := range allRows {
		if row.Kind != "hash" && !strings.HasSuffix(row.Target, ":hashes") {
			continue
		}
		if row.Kind != "hash" || row.Result != "executed" || row.Action == nil ||
			row.ExitCode == nil || *row.ExitCode != 0 || row.Outputs != nil {
			t.Errorf("unexpected hash action row: %+v", row)
			continue
		}
		if _, exists := logged[row.Target]; exists {
			t.Errorf("duplicate row for the single worker execution of %s", row.Target)
		}
		logged[row.Target] = *row.Action
	}
	record, err := json.Marshal(struct {
		Worker map[string]string `json:"worker_executions"`
		Logged map[string]string `json:"lake_executions"`
		Other  int               `json:"lake_other_executed"`
		Rows   int               `json:"lake_log_rows"`
	}{worker, logged, count, len(allRows)})
	integrityOK(t, err)
	t.Logf("HASH_ACTION_ACCOUNTING %s", record)
	t.Logf("Lake summary: %s", tail[0])
	if count != len(worker) || len(logged) != len(worker) {
		t.Errorf("Lake must count and log both successful worker hash executions")
	}
	for target, action := range worker {
		if logged[target] != action {
			t.Errorf("Lake log did not record the worker execution of %s (%s)", target, action)
		}
	}
}

func TestNativeHashDeadlineAccounting(t *testing.T) {
	c := startCachePolicyCase(t)
	isObjectHash := func(cmd *repb.Command) bool {
		args := cmd.GetArguments()
		return len(args) == 4 && args[1] == "--run" && args[2] == "lakehash.lean" &&
			strings.HasSuffix(args[3], "/Leaf.c.o.export")
	}
	calls := observeNativeRoute(c, func(cmd *repb.Command) *repb.ExecuteResponse {
		if isObjectHash(cmd) {
			return sessionReply(codes.DeadlineExceeded, "fixture deadline for the native object hash")
		}
		return nil
	})
	extra := append(slices.Clone(lazyCoreService), "LAKE_REMOTE_EXEC_FALLBACK=fail",
		"LAKE_REMOTE_EXEC_PATH="+os.Getenv("PATH"))
	seed := append(slices.Clone(extra), "LAKE_REMOTE_EXEC_LAZY=0")
	if out, err := c.run(t, nativeHoldingTree(t), true, seed, "build", "+Leaf:c.o.export"); err != nil {
		t.Fatalf("eager seed did not build the native object: %v\n%s", err, out)
	}
	before := len(calls())
	c.cache = filepath.Join(t.TempDir(), "cache")
	log := filepath.Join(t.TempDir(), "lake.jsonl")
	env := append(slices.Clone(extra), "LAKE_REMOTE_EXEC_LAZY=1", "LAKE_REMOTE_EXEC_LOG="+log)
	out, err := c.run(t, nativeHoldingTree(t), true, env, "build", "+Leaf:c.o.export")
	nativeRouteExit(t, out, err, 1)
	worker := ""
	for _, call := range calls()[before:] {
		if isObjectHash(call.command) {
			if worker != "" || call.reply.GetStatus().GetCode() != int32(codes.DeadlineExceeded) {
				t.Fatalf("native object hash unexpectedly retried or did not time out: %v", call.reply)
			}
			worker = call.id.String()
		}
	}
	if worker == "" || c.compiles.Load() != 1 {
		t.Fatalf("the cached native build did not reach the object hash deadline:\n%s", out)
	}
	var logged []nativeRouteRow
	for _, row := range nativeRouteLogRows(t, log) {
		if row.Kind == "hash" && strings.HasSuffix(row.Target, "Leaf:c.o.export:hashes") {
			logged = append(logged, row)
		}
	}
	if len(logged) != 1 || logged[0].Result != "timeout" || logged[0].Action == nil ||
		*logged[0].Action != worker || logged[0].ExitCode != nil {
		t.Errorf("native hash deadline should have one timeout row for worker action %s, got %+v", worker, logged)
	}
	if !strings.Contains(out, "other actions: 1 cached, 2 executed, 0 local") {
		t.Errorf("want the native cache hit, the module hash and the native hash deadline:\n%s", out)
	}
}

func TestHashAccountingDoesNotGuessAfterStdoutFetchFails(t *testing.T) {
	c := startCachePolicyCase(t)
	isHash := func(cmd *repb.Command) bool {
		args := cmd.GetArguments()
		return len(args) > 3 && args[1] == "--run" && args[2] == "lakehash.lean"
	}
	var stdout atomic.Pointer[digest.Digest]
	var faults atomic.Int64
	worker := c.fake.handler
	c.fake.handler = func(req *repb.ExecuteRequest) (*repb.ExecuteResponse, error) {
		reply, err := worker(req)
		if err != nil || len(reply.GetResult().GetStdoutRaw()) == 0 {
			return reply, err
		}
		action, command := new(repb.Action), new(repb.Command)
		if err := c.fake.object(req.GetActionDigest(), action); err != nil {
			return nil, err
		}
		if err := c.fake.object(action.GetCommandDigest(), command); err != nil {
			return nil, err
		}
		if isHash(command) {
			result := reply.GetResult()
			d := c.fake.CAS.Put(result.GetStdoutRaw())
			result.StdoutDigest, result.StdoutRaw = d.ToProto(), nil
			c.fake.cache.Put(digest.NewFromProtoUnvalidated(req.GetActionDigest()), result)
			stdout.Store(&d)
		}
		return reply, nil
	}
	c.fake.CAS.byteStreamFault = func(d digest.Digest) error {
		if current := stdout.Load(); current != nil && *current == d {
			faults.Add(1)
			return status.Error(codes.DeadlineExceeded, "fixture failed to fetch hash stdout")
		}
		return nil
	}
	calls := observeNativeRoute(c, nil)
	newTree := func(t *testing.T) string {
		return writeCacheTestTree(t, lazyCorePackage, map[string]string{"P/A.lean": lazyCoreChain["P/A.lean"]})
	}
	seed := append(slices.Clone(lazyCoreService), "LAKE_REMOTE_EXEC_LAZY=0")
	if out, err := c.run(t, newTree(t), true, seed, "build", "+P.A:elabArts"); err != nil {
		t.Fatalf("eager compiler cache seed: %v\n%s", err, out)
	}
	action := ""
	for _, mode := range []string{"executed", "cache-answer"} {
		t.Run(mode, func(t *testing.T) {
			before, beforeFaults := len(calls()), faults.Load()
			root := newTree(t)
			log := filepath.Join(t.TempDir(), "lake.jsonl")
			c.cache = filepath.Join(t.TempDir(), "cache")
			env := append(slices.Clone(lazyCoreService), "LAKE_REMOTE_EXEC_LAZY=1", "LAKE_REMOTE_EXEC_LOG="+log)
			out, _ := c.run(t, root, true, env, "build", "+P.A:elabArts")
			var executions []string
			for _, call := range calls()[before:] {
				if isHash(call.command) {
					if call.reply.GetCachedResult() || call.reply.GetResult().GetExitCode() != 0 {
						t.Fatalf("fixture did not produce a completed fresh hash result: %v", call.reply)
					}
					executions = append(executions, call.id.String())
				}
			}
			if mode == "executed" && len(executions) == 1 {
				action = executions[0]
			} else if mode == "executed" || len(executions) != 0 || action == "" {
				t.Fatalf("wrong hash executions for %s: %v", mode, executions)
			}
			if faults.Load() == beforeFaults || c.compiles.Load() != 1 {
				t.Fatalf("the fixture missed the cached compile or the hash stdout failure:\n%s", out)
			}
			var rows []nativeRouteRow
			for _, row := range nativeRouteLogRows(t, log) {
				if row.Kind == "hash" {
					rows = append(rows, row)
				}
			}
			if len(rows) != 1 || rows[0].Target != "P.A:hashes" || rows[0].Result != "unknown" ||
				rows[0].Action == nil || *rows[0].Action != action || rows[0].ExitCode != nil {
				t.Errorf("want one unknown row for the hash action %s, got %+v", action, rows)
			}
			if !strings.Contains(out, "other actions: 0 cached, 0 executed, 0 local") ||
				!strings.Contains(out, "lake: unknown hash actions: 1\n") {
				t.Errorf("the hash stdout failure must count as unknown only:\n%s", out)
			}
		})
	}
}

func TestHashAccountingDistinguishesUnreadableStderr(t *testing.T) {
	for _, unreadable := range []bool{false, true} {
		name := "readable-server-error"
		if unreadable {
			name = "unreadable-result-stderr"
		}
		t.Run(name, func(t *testing.T) {
			c := startCachePolicyCase(t)
			isHash := func(cmd *repb.Command) bool {
				args := cmd.GetArguments()
				return len(args) > 3 && args[1] == "--run" && args[2] == "lakehash.lean"
			}
			const diagnostic = "fixture worker diagnostic"
			stderr := c.fake.CAS.Put([]byte(diagnostic + "\n"))
			var faults atomic.Int64
			worker := c.fake.handler
			c.fake.handler = func(req *repb.ExecuteRequest) (*repb.ExecuteResponse, error) {
				reply, err := worker(req)
				if err != nil || reply.GetResult() == nil {
					return reply, err
				}
				action, command := new(repb.Action), new(repb.Command)
				if err := c.fake.object(req.GetActionDigest(), action); err != nil {
					return nil, err
				}
				if err := c.fake.object(action.GetCommandDigest(), command); err != nil {
					return nil, err
				}
				if isHash(command) {
					reply.Result.StderrDigest, reply.Result.StderrRaw = stderr.ToProto(), nil
					if unreadable {
						// The SDK prints the message first. These bytes match the missing stderr exactly.
						reply.Result.ExitCode = 1
						reply.Message = diagnostic
					} else {
						reply.Status = status.New(codes.InvalidArgument, "fixture Execute failed").Proto()
						reply.Message = "server added this message before the worker diagnostic"
					}
				}
				return reply, nil
			}
			c.fake.CAS.byteStreamFault = func(d digest.Digest) error {
				if unreadable && d == stderr {
					faults.Add(1)
					return status.Error(codes.PermissionDenied, "fixture refused hash stderr")
				}
				return nil
			}
			calls := observeNativeRoute(c, nil)
			tree := func() string {
				return writeCacheTestTree(t, lazyCorePackage, map[string]string{"P/A.lean": lazyCoreChain["P/A.lean"]})
			}
			seed := append(slices.Clone(lazyCoreService), "LAKE_REMOTE_EXEC_LAZY=0")
			if out, err := c.run(t, tree(), true, seed, "build", "+P.A:elabArts"); err != nil {
				t.Fatalf("eager compiler cache seed: %v\n%s", err, out)
			}
			before, reads := len(calls()), c.fake.CAS.BlobReads(stderr)
			c.cache = filepath.Join(t.TempDir(), "cache")
			log := filepath.Join(t.TempDir(), "lake.jsonl")
			env := append(slices.Clone(lazyCoreService), "LAKE_REMOTE_EXEC_LAZY=1", "LAKE_REMOTE_EXEC_LOG="+log)
			out, err := c.run(t, tree(), true, env, "build", "+P.A:elabArts")
			seen := ""
			expectStatus := codes.InvalidArgument
			if unreadable {
				expectStatus = codes.OK
			}
			for _, call := range calls()[before:] {
				if isHash(call.command) {
					stream := call.reply.GetResult().GetStderrDigest()
					if (seen != "" && seen != call.id.String()) || call.reply.GetStatus().GetCode() != int32(expectStatus) ||
						stream.GetHash() != stderr.Hash || stream.GetSizeBytes() != stderr.Size {
						t.Fatalf("wrong worker result for the %s control: %v", name, call.reply)
					}
					seen = call.id.String()
				}
			}
			if seen == "" || c.compiles.Load() != 1 ||
				(unreadable && faults.Load() == 0) || (!unreadable && c.fake.CAS.BlobReads(stderr) == reads) {
				t.Fatalf("the fixture missed the hash action, cache hit, or stream fetch for %s:\n%s", name, out)
			}
			var rows []nativeRouteRow
			for _, row := range nativeRouteLogRows(t, log) {
				if row.Kind == "hash" {
					rows = append(rows, row)
				}
			}
			hasUnknown := strings.Contains(out, "lake: unknown hash actions: 1\n")
			if !strings.Contains(out, "other actions: 0 cached, 0 executed, 0 local") {
				t.Errorf("the uncertain worker result changed the cache or execution totals:\n%s", out)
			}
			if unreadable {
				if len(rows) != 1 || rows[0].Result != "unknown" || rows[0].Action == nil ||
					*rows[0].Action != seen || rows[0].ExitCode != nil || !hasUnknown {
					t.Errorf("unreadable stderr needs one unknown row and count, got %+v:\n%s", rows, out)
				}
			} else if err == nil || !strings.Contains(out, "code = InvalidArgument desc = fixture Execute failed") {
				t.Errorf("Lake did not report the readable worker response's server error: %v\n%s", err, out)
			} else if len(rows) != 0 || hasUnknown {
				t.Errorf("readable server diagnostics must not count as unknown, got %+v:\n%s", rows, out)
			}
		})
	}
}
