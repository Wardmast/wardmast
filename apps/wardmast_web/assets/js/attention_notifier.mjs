// Browser notifications and the title/favicon unread badge for the
// coordinator inbox (bd-9bm07g).
//
// `Layouts.app/1` renders `#attention-notifier` with `data-items`, a JSON list
// of `{id, title}` for the unread coordinator mail (review-gate events arrive
// as that mail). On every patch the hook diffs the ids against what it has
// already seen. While the tab is hidden, new ids bump the title prefix
// ("(3) Page") and the favicon badge and — only if the operator granted
// permission — raise a `Notification`.
//
// Permission is requested from exactly one place: the click on
// `#enable-notifications`. Nothing here ever calls `requestPermission` on its
// own, and `notify` checks `permission === "granted"` every time.

const BADGE_RE = /^\(\d+\)\s+/

export function parseItems(raw) {
  try {
    const items = JSON.parse(raw)
    return Array.isArray(items) ? items.filter((i) => i && i.id != null) : []
  } catch (_error) {
    return []
  }
}

export function permissionState(N) {
  return N && typeof N.permission === "string" ? N.permission : "unsupported"
}

export function applyTitleBadge(doc, count) {
  const base = doc.title.replace(BADGE_RE, "")
  doc.title = count > 0 ? `(${count}) ${base}` : base
}

// Draws the unread count onto the current favicon. Browser-only; guarded so a
// missing canvas never breaks the hook.
function canvasFavicon(doc) {
  let original = null
  return (count) => {
    try {
      const link = doc.querySelector("link[rel~='icon']")
      if (!link) return
      if (original === null) original = link.href
      if (count <= 0) {
        link.href = original
        return
      }
      const img = new Image()
      img.onload = () => {
        const canvas = doc.createElement("canvas")
        canvas.width = canvas.height = 32
        const ctx = canvas.getContext("2d")
        ctx.drawImage(img, 0, 0, 32, 32)
        ctx.fillStyle = "#d93025"
        ctx.beginPath()
        ctx.arc(22, 10, 10, 0, 2 * Math.PI)
        ctx.fill()
        link.type = "image/png"
        link.href = canvas.toDataURL("image/png")
      }
      img.src = original
    } catch (_error) {
      // Favicon badge is best-effort; the title badge still works.
    }
  }
}

export const AttentionNotifier = {
  mounted() {
    const env = this.env || {
      doc: document,
      Notification: typeof Notification === "undefined" ? undefined : Notification,
      setFavicon: canvasFavicon(document)
    }
    this.env = env
    // The inbox loads asynchronously: until `data-loaded="true"` the item list
    // is a placeholder, and the first loaded snapshot is the baseline (mail
    // that was already there), not news.
    this.baselined = this.el.dataset.loaded === "true"
    this.seen = this.baselined
      ? new Set(parseItems(this.el.dataset.items).map((i) => String(i.id)))
      : new Set()
    this.unseen = 0

    this.onVisibility = () => {
      if (!env.doc.hidden) {
        this.unseen = 0
        this.render()
      }
    }
    env.doc.addEventListener("visibilitychange", this.onVisibility)

    const button = this.el.querySelector("#enable-notifications")
    const syncButton = () => {
      if (!button || !button.setAttribute) return
      const state = permissionState(env.Notification)
      button.setAttribute("data-permission", state)
      button.hidden = state === "unsupported"
    }
    syncButton()
    if (button) {
      this.onEnable = (event) => {
        if (event && event.preventDefault) event.preventDefault()
        const N = env.Notification
        if (permissionState(N) !== "default" || typeof N.requestPermission !== "function") return
        const result = N.requestPermission()
        if (result && typeof result.then === "function") result.then(syncButton, syncButton)
        else syncButton()
      }
      button.addEventListener("click", this.onEnable)
    }
  },

  updated() {
    const env = this.env
    if (this.el.dataset.loaded !== "true") return
    const items = parseItems(this.el.dataset.items)
    if (!this.baselined) {
      this.baselined = true
      this.seen = new Set(items.map((i) => String(i.id)))
      return
    }
    const fresh = items.filter((i) => !this.seen.has(String(i.id)))
    this.seen = new Set(items.map((i) => String(i.id)))
    if (fresh.length === 0 || !env.doc.hidden) return

    this.unseen += fresh.length
    this.render()
    this.notify(fresh)
  },

  destroyed() {
    if (this.env) {
      this.env.doc.removeEventListener("visibilitychange", this.onVisibility)
      applyTitleBadge(this.env.doc, 0)
    }
  },

  render() {
    applyTitleBadge(this.env.doc, this.unseen)
    this.env.setFavicon(this.unseen)
  },

  notify(fresh) {
    const N = this.env.Notification
    if (permissionState(N) !== "granted") return
    const first = fresh[0]
    const title = fresh.length > 1 ? `${fresh.length} new coordinator messages` : first.title
    try {
      new N(title, {body: first.title, tag: "wardmast-attention"})
    } catch (_error) {
      // Some browsers only allow notifications from a service worker.
    }
  }
}
