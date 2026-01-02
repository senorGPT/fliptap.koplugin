local _ = require("gettext")

return {
    name = "fliptap",
    fullname = _("FlipTap"),
    version = "0.1.0",
    description = _([[Remote page turning for KOReader over HTTP.

Run FlipTap from the main menu, then send POST requests to:
- /next (next page)
- /prev (previous page)

Requests must include the token shown in the UI (query: ?token=... or header: Authorization: Bearer <token>).

Also provides a simple controller page at GET / (requires token).]]),
}


