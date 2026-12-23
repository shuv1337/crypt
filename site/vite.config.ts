import { readFileSync } from "node:fs"
import { resolve } from "node:path"
import { defineConfig, loadEnv, type Plugin } from "vite"

/**
 * sitemap.xml, llms.txt, llms-full.txt and index.md, generated from the site URL and content/. The site lives under
 * anoma.ly/crypt, so robots.txt belongs to anoma.ly's root and isn't shipped from here.
 */
function crawlFiles(site: string, base: string): Plugin {
  const page = readFileSync(resolve(import.meta.dirname, "content/index.md"), "utf8")
  const files: Record<string, string> = {
    "sitemap.xml": [
      `<?xml version="1.0" encoding="UTF-8"?>`,
      `<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">`,
      ...["/", "/whats-new/", "/privacy/", "/terms/"].map((p) => `  <url><loc>${site}${p}</loc></url>`),
      `</urlset>`,
      "",
    ].join("\n"),
    "llms.txt": [
      "# Crypt",
      "",
      "> A fast, private email app for Mac, Windows, Linux and the browser, from Anomaly. It works with Gmail, Outlook, iCloud, Fastmail and any other email, and keeps your mail on your own computer. There is no Crypt account and zero built-in AI. Anomaly never receives your app passwords or sign-in tokens.",
      "",
      "## Docs",
      "",
      `- [Homepage as Markdown](${site}/index.md): what Crypt is, what is new in 0.3.0 and the downloads`,
      `- [What's new in 0.3.0](${site}/whats-new/): switching from any email, the built-in web server, wildcard reply addresses, the calmer inbox, OpenCode and MCP`,
      `- [Privacy policy](${site}/privacy/): data handled, local storage, when data leaves your computer, Limited Use`,
      `- [Terms](${site}/terms/): terms for using Crypt`,
      "- [GitHub](https://github.com/anomalyco/crypt): source code and releases",
      "",
      "## Optional",
      "",
      `- [Full text](${site}/llms-full.txt): the homepage in one file`,
      "",
    ].join("\n"),
    "llms-full.txt": page,
    "index.md": page,
  }
  const type = (name: string) =>
    name.endsWith(".md") ? "text/markdown; charset=utf-8" : name.endsWith(".xml") ? "application/xml" : "text/plain; charset=utf-8"
  const root = (req: { url?: string }, res: { statusCode: number; setHeader(k: string, v: string): void; end(): void }) => {
    const path = req.url?.split("?")[0] ?? ""
    if (path !== "/" && path !== base.slice(0, -1)) return false
    res.statusCode = 302
    res.setHeader("Location", base)
    res.end()
    return true
  }
  return {
    name: "crawl-files",
    configureServer(server) {
      server.middlewares.use((req, res, next) => {
        if (root(req, res)) return
        const path = req.url?.split("?")[0] ?? ""
        const name = path.startsWith(base) ? path.slice(base.length) : ""
        const body = files[name]
        if (body === undefined) return next()
        res.setHeader("Content-Type", type(name))
        res.end(body)
      })
    },
    configurePreviewServer(server) {
      server.middlewares.use((req, res, next) => {
        if (!root(req, res)) next()
      })
    },
    generateBundle() {
      for (const [fileName, source] of Object.entries(files)) this.emitFile({ type: "asset", fileName, source })
    },
  }
}

export default defineConfig(({ mode }) => {
  const env = loadEnv(mode, import.meta.dirname, "VITE_")
  const site = (process.env.VITE_SITE_URL ?? env.VITE_SITE_URL ?? "https://anoma.ly/crypt").replace(/\/$/, "")
  // The pages read %VITE_SITE_URL% for canonical and preview URLs; set it when nothing else did.
  process.env.VITE_SITE_URL = site
  // Served under the site URL's path (/crypt/), and built into dist/crypt so the folder maps onto that path as is.
  const base = `${new URL(site).pathname.replace(/\/$/, "")}/`
  // Extra host names the dev and preview servers answer to, e.g. VITE_ALLOWED_HOSTS=.example.ts.net
  const hosts = (process.env.VITE_ALLOWED_HOSTS ?? "").split(",").map((h) => h.trim()).filter(Boolean)
  return {
    base,
    plugins: [crawlFiles(site, base)],
    server: { port: 5231, strictPort: true, allowedHosts: hosts },
    preview: { port: 5232, strictPort: true, allowedHosts: hosts },
    build: {
      target: "es2022",
      outDir: resolve(import.meta.dirname, "dist", base.slice(1)),
      emptyOutDir: true,
      // The homepage film (src/show/) loads only when it is launched, never with the page: no modulepreload links,
      // no polyfill and no preload helper in the page's script (the film's chunk has no dependencies to preload).
      modulePreload: false,
      rollupOptions: {
        input: {
          main: resolve(import.meta.dirname, "index.html"),
          whatsNew: resolve(import.meta.dirname, "whats-new/index.html"),
          privacy: resolve(import.meta.dirname, "privacy/index.html"),
          terms: resolve(import.meta.dirname, "terms/index.html"),
          notFound: resolve(import.meta.dirname, "404.html"),
        },
        output: {
          // The lazy film chunk is named for what it is, so the built pages can be checked for any reference to it.
          chunkFileNames: (chunk) =>
            chunk.facadeModuleId?.includes("/src/show/") ? "assets/show-[hash].js" : "assets/[name]-[hash].js",
        },
      },
    },
  }
})
