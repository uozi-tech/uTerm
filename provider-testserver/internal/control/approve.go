package control

import (
	"html/template"
	"net/http"
	"strings"
	"time"
)

// 批准页（3.2 第 2 步）：参考 Provider 不登录，谁打开都能批准，只用于测试。
var approveTemplate = template.Must(template.New("approve").Parse(`<!doctype html>
<meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>{{.Name}}</title>
<body style="font: 16px system-ui; max-width: 28em; margin: 3em auto">
<h1>{{.Name}}</h1>
{{if .Done}}<p>{{.Done}}</p>{{else}}
<form method="post">
<p>Check that this code matches the one on your device, then approve it.</p>
<p><input name="user_code" value="{{.Code}}" autocomplete="off" style="font: 24px monospace"></p>
<p><button name="decision" value="approve">Approve</button> <button name="decision" value="deny">Deny</button></p>
</form>{{end}}`))

type approveView struct {
	Name string
	Code string
	Done string
}

func (s *Server) approvePage(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	approveTemplate.Execute(w, approveView{Name: s.cfg.Name, Code: r.URL.Query().Get("user_code")})
}

func (s *Server) approveSubmit(w http.ResponseWriter, r *http.Request) {
	code := strings.ToUpper(strings.TrimSpace(r.FormValue("user_code")))
	approve := r.FormValue("decision") == "approve"
	done := "No pending request has this code."
	s.mu.Lock()
	for _, a := range s.auths {
		if a.userCode == code && a.state == "pending" && time.Now().Before(a.expires) {
			if approve {
				a.state, done = "approved", "Approved. You can go back to uTerm."
			} else {
				a.state, done = "denied", "Denied."
			}
		}
	}
	s.mu.Unlock()
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	approveTemplate.Execute(w, approveView{Name: s.cfg.Name, Done: done})
}
