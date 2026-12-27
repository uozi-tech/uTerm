// A stand-in for the Claude Code CLI. It keeps conversations on disk, so a
// resumed one can tell what it remembers.
package main

import (
	"bufio"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

func main() {
	args := os.Args[1:]
	for _, a := range args {
		if a == "--version" || a == "-v" {
			fmt.Println("2.1.358 (Claude Code)")
			return
		}
	}
	home, _ := os.UserHomeDir()
	dir := filepath.Join(home, ".fakeclaude")
	os.MkdirAll(dir, 0700)
	id, fork, resume := "", false, false
	for i, a := range args {
		switch {
		case a == "--resume" && i+1 < len(args):
			id, resume = args[i+1], true
		case strings.HasPrefix(a, "--resume="):
			id, resume = a[9:], true
		case a == "--fork-session":
			fork = true
		}
	}
	var past []string
	if resume {
		data, err := os.ReadFile(filepath.Join(dir, id))
		if err != nil {
			fmt.Fprintln(os.Stderr, "No conversation found with session ID: "+id)
			os.Exit(1)
		}
		past = strings.Split(strings.TrimSpace(string(data)), "\n")
	}
	if id == "" || fork {
		b := make([]byte, 16)
		rand.Read(b)
		id = fmt.Sprintf("%x-%x-4%x-8%x-%x", b[:4], b[4:6], b[6:7], b[7:8], b[8:14])
		id = fmt.Sprintf("%08x-%04x-4%03x-8%03x-%012x", b[:4], b[4:6], int(b[6])<<4, int(b[7])<<4, b[8:14])
	}
	out := json.NewEncoder(os.Stdout)
	type m = map[string]any
	in := bufio.NewScanner(os.Stdin)
	in.Buffer(nil, 64<<20)
	lines := make(chan m, 64)
	go func() {
		for in.Scan() {
			var v m
			if json.Unmarshal(in.Bytes(), &v) == nil {
				lines <- v
			}
		}
		close(lines)
	}()
	reply := func(v m) {
		r, _ := v["request"].(map[string]any)
		body := m{}
		if r["subtype"] == "initialize" {
			body = m{"commands": []any{}, "models": []any{m{"value": "default", "displayName": "Fake", "description": "Fake"}}, "account": m{}, "output_style": "default", "available_output_styles": []string{"default"}}
		}
		out.Encode(m{"type": "control_response", "response": m{"subtype": "success", "request_id": v["request_id"], "response": body}})
	}
	started := false
	for v := range lines {
		if v["type"] == "control_request" {
			reply(v)
			continue
		}
		if v["type"] != "user" {
			continue
		}
		if !started {
			started = true
			out.Encode(m{"type": "system", "subtype": "init", "session_id": id, "cwd": func() string { d, _ := os.Getwd(); return d }(), "tools": []string{"Bash"}, "mcp_servers": []any{}, "model": "fake", "permissionMode": "default", "slash_commands": []any{}, "apiKeySource": "none", "uuid": id})
		}
		data, _ := json.Marshal(v["message"])
		text := string(data)
		say := func(n int, s string) {
			out.Encode(m{"type": "assistant", "session_id": id, "uuid": fmt.Sprint("u", time.Now().UnixNano()), "parent_tool_use_id": nil, "message": m{"id": fmt.Sprint("msg_", len(past), "_", n), "type": "message", "role": "assistant", "model": "fake", "content": []any{m{"type": "text", "text": s}}, "usage": m{"input_tokens": 1, "output_tokens": 1}}})
		}
		if x := regexp.MustCompile(`SLOW (\d+)`).FindStringSubmatch(text); x != nil {
			n, _ := strconv.Atoi(x[1])
			for i := 1; i <= n; i++ {
				say(i, fmt.Sprintf("tick %d", i))
				time.Sleep(time.Second)
			}
		}
		if x := regexp.MustCompile(`BIG (\d+)`).FindStringSubmatch(text); x != nil {
			n, _ := strconv.Atoi(x[1])
			for i := 1; i <= n; i++ {
				say(i, fmt.Sprintf("part %d ", i)+strings.Repeat("字", 100000))
			}
		}
		note := ""
		if x := regexp.MustCompile(`ASK (\w+)`).FindStringSubmatch(text); x != nil {
			command := "touch " + x[1]
			use := m{"type": "tool_use", "id": "toolu_" + x[1], "name": "Bash", "input": m{"command": command}}
			out.Encode(m{"type": "assistant", "session_id": id, "uuid": "ask" + x[1], "parent_tool_use_id": nil, "message": m{"id": "msg_ask" + x[1], "type": "message", "role": "assistant", "model": "fake", "content": []any{use}, "usage": m{"input_tokens": 1, "output_tokens": 1}}})
			out.Encode(m{"type": "control_request", "request_id": "perm" + x[1], "request": m{"subtype": "can_use_tool", "tool_name": "Bash", "input": m{"command": command}, "tool_use_id": "toolu_" + x[1]}})
			for w := range lines {
				if w["type"] == "control_request" {
					reply(w)
					continue
				}
				if w["type"] != "control_response" {
					continue
				}
				r, _ := w["response"].(map[string]any)
				d, _ := r["response"].(map[string]any)
				note = fmt.Sprint(" permission=", d["behavior"])
				if d["behavior"] == "allow" {
					exec.Command("sh", "-c", command).Run()
				}
				break
			}
			out.Encode(m{"type": "user", "session_id": id, "uuid": "res" + x[1], "parent_tool_use_id": nil, "message": m{"role": "user", "content": []any{m{"type": "tool_result", "tool_use_id": "toolu_" + x[1], "content": "done" + note}}}})
		}
		tag := "?"
		if x := regexp.MustCompile(`TAG-(\w+)`).FindAllString(text, -1); x != nil {
			tag = x[len(x)-1]
		}
		answer := fmt.Sprintf("resumed=%v remembers=[%s] sent_history=%v%s", resume, strings.Join(past, ","), strings.Count(text, "TAG-") > 1, note)
		past = append(past, tag)
		os.WriteFile(filepath.Join(dir, id), []byte(strings.Join(past, "\n")+"\n"), 0600)
		say(999, answer)
		out.Encode(m{"type": "result", "subtype": "success", "session_id": id, "uuid": fmt.Sprint("r", time.Now().UnixNano()), "is_error": false, "result": answer, "duration_ms": 1, "duration_api_ms": 1, "num_turns": 1, "total_cost_usd": 0, "usage": m{"input_tokens": 1, "output_tokens": 1}, "permission_denials": []any{}})
	}
}
