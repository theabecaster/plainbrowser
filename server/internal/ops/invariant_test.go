package ops_test

import (
	"go/ast"
	"go/parser"
	"go/token"
	"io/fs"
	"path/filepath"
	"strings"
	"testing"
)

// The owner's invariant (2026-12-09: "only ban on my command from the
// TUI, never automated"; docs/terms.md: "Only a person ends an account,
// never a machine."): nothing in the server bans an account except the
// operator's ban command, and the restore step that re-applies bans the
// operator already made. This walks every non-test source file of the
// server and fails on any other path to a ban.
func TestOnlyTheOperatorBans(t *testing.T) {
	root := filepath.Join("..", "..")
	type rule struct {
		what    string
		allowed map[string]bool // file paths relative to the server root
	}
	calls := map[string]rule{
		"Ban":            {"a call of auth.Service.Ban", map[string]bool{"internal/ops/ops.go": true}},
		"ApplyBanObject": {"a call of auth.Service.ApplyBanObject", map[string]bool{"internal/auth/restore.go": true}},
	}
	// SQL that makes a ban: only the ban itself and the restore step. The
	// reconcile_bans job inserts tombstones too, but makes no ban: it
	// re-writes only tags an operator's standing ban already wrote (an
	// account banned now, read under the ban's locks; only that account's own
	// sign-in methods' tags), the rows the tag-only key lost before migration
	// 0044. TestSharedTombstoneTag (flowtest) pins both limits.
	sql := map[string]rule{
		"set banned_at = coalesce": {"a write of banned_at", map[string]bool{"internal/auth/moderation.go": true}},
		"insert into tombstones":   {"a tombstone insert", map[string]bool{"internal/auth/moderation.go": true, "internal/auth/banreconcile.go": true}},
		"insert into sanctions":    {"a sanctions insert", map[string]bool{"internal/auth/moderation.go": true}},
	}
	var banCommandCallers []string
	found := map[string]int{}
	err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() || !strings.HasSuffix(path, ".go") || strings.HasSuffix(path, "_test.go") {
			return err
		}
		rel, _ := filepath.Rel(root, path)
		rel = filepath.ToSlash(rel)
		fset := token.NewFileSet()
		f, err := parser.ParseFile(fset, path, nil, 0)
		if err != nil {
			return err
		}
		var fn string
		ast.Inspect(f, func(n ast.Node) bool {
			switch x := n.(type) {
			case *ast.FuncDecl:
				fn = x.Name.Name
			case *ast.CallExpr:
				sel, ok := x.Fun.(*ast.SelectorExpr)
				if !ok {
					return true
				}
				if r, ok := calls[sel.Sel.Name]; ok {
					found[sel.Sel.Name]++
					if !r.allowed[rel] {
						t.Errorf("%s: %s outside the operator's command (%s)", fset.Position(x.Pos()), r.what, rel)
					}
				}
				if sel.Sel.Name == "ban" && rel == "internal/ops/ops.go" {
					banCommandCallers = append(banCommandCallers, fn)
				}
			case *ast.BasicLit:
				if x.Kind != token.STRING {
					return true
				}
				s := strings.Join(strings.Fields(strings.ToLower(x.Value)), " ")
				for pat, r := range sql {
					if strings.Contains(s, pat) {
						found[pat]++
						if !r.allowed[rel] {
							t.Errorf("%s: %s outside the ban (%s)", fset.Position(x.Pos()), r.what, rel)
						}
					}
				}
			}
			return true
		})
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	// The walk really saw them (a rename would make this test pass blind).
	for name := range calls {
		if found[name] == 0 {
			t.Errorf("no call of %s found: update this test", name)
		}
	}
	for pat := range sql {
		if found[pat] == 0 {
			t.Errorf("no %q found: update this test", pat)
		}
	}
	// The ban command runs only when the operator types it: Run's dispatch
	// (with or without --json).
	if len(banCommandCallers) != 1 || banCommandCallers[0] != "dispatch" {
		t.Errorf("the ban command is called from %v, not only from Run's dispatch", banCommandCallers)
	}
}
