package web

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The served documents are the repository's: docs/privacy.md and docs/terms.md.
// Each has a Spanish courtesy translation beside it; scripts/l10n.py lint
// fails when the English changes and the Spanish is not brought up to date.
func TestLegalCopies(t *testing.T) {
	for _, name := range []string{"privacy.md", "terms.md"} {
		doc, err := os.ReadFile(filepath.Join("..", "..", "..", "docs", name))
		if err != nil {
			t.Fatal(err)
		}
		copied, err := os.ReadFile(name)
		if err != nil {
			t.Fatal(err)
		}
		if string(doc) != string(copied) {
			t.Errorf("server/internal/web/%s differs from docs/%s: copy it", name, name)
		}
		es, err := os.ReadFile(strings.TrimSuffix(name, ".md") + ".es.md")
		if err != nil || !strings.Contains(string(es), "rige la versión en inglés") {
			t.Errorf("%s: the Spanish translation is missing or lacks the governing-language line", name)
		}
	}
}

// The App Store's privacy policy URL and the terms the app links (guideline
// 1.2, 5.1.1(i)): served on every web host, with no support address needed.
func TestLegalPages(t *testing.T) {
	s, _ := site(t, nil)
	for path, want := range map[string][]string{
		"/privacy": {"<title>Plain: Privacy Policy</title>", "<h1>Privacy</h1>", "<strong>Delete Account</strong>",
			"<code>nytimes.com</code>", `<a href="https://plainbrowser.com/support">https://plainbrowser.com/support</a>.`,
			"<strong>Who else handles it:</strong>",
			"run on Railway. Like most hosts, Railway keeps a log of the requests to Plain&#39;s server for up to 30 days"},
		"/terms": {"<title>Plain: Terms of Use</title>", "<h1>Terms of Use</h1>", "<h2>What is not allowed</h2>",
			"Plain does not tolerate objectionable content or abusive users.", "<ol>", "<li><strong>Child safety.</strong>",
			"acts within 24 hours", `<a href="https://plainbrowser.com/support">`},
		// The Spanish courtesy translation, for an app in Spanish; English governs.
		"/privacy?lang=es": {`<html lang="es">`, "<title>Plain: Política de privacidad</title>", "<h1>Privacidad</h1>",
			"rige la versión en inglés: " + `<a href="https://plainbrowser.com/privacy">`, "<strong>Eliminar cuenta</strong>",
			"<code>nytimes.com</code>", "<strong>Quién más maneja tus datos:</strong>",
			"funcionan en Railway. Como la mayoría de los servicios de alojamiento, Railway guarda un registro de las solicitudes"},
		"/terms?lang=es": {`<html lang="es">`, "<title>Plain: Términos de uso</title>", "<h1>Términos de uso</h1>",
			"rige la versión en inglés: " + `<a href="https://plainbrowser.com/terms">`, "<h2>Lo que no está permitido</h2>",
			"<li><strong>Seguridad infantil.</strong>", "actúa en un plazo de 24 horas"},
		// Any other language gets the English.
		"/privacy?lang=fr": {`<html lang="en">`, "<title>Plain: Privacy Policy</title>"},
		"/terms?lang=fr":   {`<html lang="en">`, "<title>Plain: Terms of Use</title>"},
	} {
		rec := do(s, "GET", path)
		if rec.Code != 200 || rec.Header().Get("Content-Type") != "text/html; charset=utf-8" ||
			rec.Header().Get("Cache-Control") != "public, max-age=300" {
			t.Fatalf("%s: %d %v", path, rec.Code, rec.Header())
		}
		webHeaders(t, rec, false)
		lang := "en"
		if strings.HasSuffix(path, "?lang=es") {
			lang = "es"
		}
		if got := rec.Header().Get("Content-Language"); got != lang {
			t.Errorf("%s: Content-Language %q, want %q", path, got, lang)
		}
		body := rec.Body.String()
		for _, w := range want {
			if !strings.Contains(body, w) {
				t.Errorf("%s: missing %s", path, w)
			}
		}
		if strings.Contains(body, "<script") || strings.Contains(body, "**") || strings.Contains(body, "`") {
			t.Errorf("%s: unrendered or unsafe: %s", path, body)
		}
		if rec := do(s, "HEAD", path); rec.Code != 200 || rec.Body.Len() != 0 || rec.Header().Get("Content-Language") != lang {
			t.Errorf("%s HEAD: %d", path, rec.Code)
		}
		if rec := do(s, "POST", path); rec.Code != 405 {
			t.Errorf("%s POST: %d", path, rec.Code)
		}
	}
	if rec := do(s, "GET", "/privacy/x"); rec.Code != 404 {
		t.Errorf("/privacy/x: %d", rec.Code)
	}
}

// Every paragraph of the site owners' additions, as the owner approved the
// Spanish (2026-12-24), is served.
func TestSpanishSiteOwnerText(t *testing.T) {
	s, _ := site(t, nil)
	for path, want := range map[string][]string{
		"/privacy?lang=es": {"Actualizado el 31 de diciembre de 2026.",
			`Quien es dueño de un sitio puede administrar sus comentarios: demuestra que el sitio es suyo agregando un registro a su dominio, y entonces puede ocultar comentarios, anclar uno, poner la conversación en modo lento o desactivarla. Un comentario oculto por el dueño no se elimina: cualquiera puede abrirlo en "Ocultos por" el sitio. El dueño ve lo mismo que todos, tu nombre de usuario y tu comentario, y nada más: ni quién eres, ni quién reportó un comentario, ni quién leyó la conversación. Si administras un sitio, el servidor de Plain guarda el nombre del sitio con tu cuenta, el valor del registro, cuándo lo encontró Plain por última vez y una lista de lo que ocultaste, anclaste o cambiaste. Plain no muestra a nadie qué cuenta administra un sitio, y el registro no nombra a nadie. Aun así, alguien que siga tanto tus comentarios como la conversación de un sitio podría adivinarlo, por ejemplo si ambos cambian en el mismo momento. Cuando dejas de administrar un sitio, se deshace lo que configuraste. Plain conserva la solicitud y la lista de lo que se hizo hasta 400 días, por si hay disputas, y quita tu cuenta de ellas cuando eliminas tu cuenta. El dueño de un sitio también puede escribir a Plain para desactivar sus comentarios.`,
			`Para revisar el registro de un sitio, el servidor de Plain lo consulta por el nombre del sitio en tres servicios públicos de DNS (Cloudflare, Google y Quad9). Ellos ven el nombre del sitio y el registro, nunca una cuenta ni nada sobre quien lee.`,
			`Una notificación sobre un sitio que administras nombra el sitio, y el servicio de notificaciones de Apple la transporta.`,
		},
		"/terms?lang=es": {"Actualizado el 31 de diciembre de 2026.", "Si tienes un sitio",
			`Puedes administrar los comentarios de tu sitio en Plain agregando un registro a su dominio. Hazlo solo con sitios que controlas. El registro debe seguir ahí; cuando Plain ya no lo encuentra, tu control termina.`,
			`Puedes ocultar comentarios, anclar uno, poner la conversación en modo lento o desactivarla. Los comentarios no pasan a ser tuyos: siguen siendo comentarios públicos de personas que usan Plain, y Plain decide qué se elimina.`,
			`No uses estos controles para acosar a nadie. Plain puede terminar tu control de un sitio en cualquier momento.`,
			`Tus propios comentarios siguen las reglas de Plain y se pueden reportar como los de cualquiera.`,
			`En un sitio que administra su dueño, el dueño puede ocultar un comentario; Reportar sigue llegando a Plain.`,
		},
		"/site?lang=es": {
			`Las personas que usan Plain pueden comentar en cualquier sitio web. Si el sitio es tuyo, puedes administrar sus comentarios.`,
			`**Qué hace el registro.** Es un registro TXT en tu dominio. Le dice a Plain que la persona que te lo envió puede administrar los comentarios del sitio: ocultar un comentario, anclar uno, poner la conversación en modo lento o desactivarla. No cambia nada más de tu sitio ni de tu correo.`,
			`**Agrégalo solo si sabes quién lo envió.**`,
			`**Para revocarlo,** borra el registro. Plain lo revisa todos los días y le quita el control a esa persona cuando ya no está.`,
		},
	} {
		body := do(s, "GET", path).Body.String()
		for _, w := range want {
			if !strings.Contains(body, renderInline(w)) {
				t.Errorf("%s: missing %s", path, w)
			}
		}
	}
}

func TestRenderDoc(t *testing.T) {
	got := renderDoc("# T <b>\n\npara one\nstill one & `a<b>**c**`\n\n- **x:** see https://e.com/a?b=1&c=2.\n- y\ncontinued\n1. one\n2. two\n\nend")
	want := "<h1>T &lt;b&gt;</h1>\n" +
		"<p>para one still one &amp; <code>a&lt;b&gt;**c**</code></p>\n" +
		"<ul>\n<li><strong>x:</strong> see <a href=\"https://e.com/a?b=1&amp;c=2\">https://e.com/a?b=1&amp;c=2</a>.</li>\n" +
		"<li>y continued</li>\n</ul>\n<ol>\n<li>one</li>\n<li>two</li>\n</ol>\n<p>end</p>\n"
	if got != want {
		t.Errorf("got\n%s\nwant\n%s", got, want)
	}
}

// The privacy policy's placeholders are filled from the server's Plain Team
// configuration ({PROVIDER} the processor, {N} its days); the served page
// never holds a bare "{", with or without a Plain Team.
func TestPrivacyPlaceholdersAreFilled(t *testing.T) {
	if !strings.Contains(privacyText, "{PROVIDER}") || !strings.Contains(privacyText, "{N}") {
		t.Fatal("the policy has no placeholders to fill: update this test")
	}
	for _, c := range []struct {
		path      string
		processor string
		days      int
		want      []string
	}{
		{"/privacy", "Example Co.", 30, []string{"asks Example Co. for the answer", "deletes them within 30 days"}},
		{"/privacy", "", 0, []string{"the AI provider Plain Team uses", "within a few days"}},
		{"/privacy?lang=es", "Example Co.", 30, []string{"le pide la respuesta a Example Co.", "los elimina en un plazo de 30 días"}},
		{"/privacy?lang=es", "", 0, []string{"el servicio de IA que usa Plain Team", "en un plazo de unos pocos días"}},
	} {
		s, _ := site(t, func(cfg *Config) { cfg.TeamProcessor, cfg.TeamRetentionDays = c.processor, c.days })
		page := do(s, "GET", c.path).Body.String()
		// The document itself (the page's style sheet has its own braces).
		body := page[strings.Index(page, "<main>"):strings.Index(page, "</main>")]
		if strings.Contains(body, "{") || strings.Contains(body, "}") {
			i := strings.Index(body, "{")
			t.Fatalf("%q: a placeholder is left: %q", c.processor, body[i:min(len(body), i+40)])
		}
		for _, w := range c.want {
			if !strings.Contains(body, w) {
				t.Errorf("%q: the page lacks %q", c.processor, w)
			}
		}
	}
}
