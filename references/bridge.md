# Connecting to Figma without the MCP: the bridge

## Why it exists

The official Figma MCP server is the easy way in, but it is not always there: it may not
be installed or logged in for this session, and on a Starter plan it stops answering after
roughly twenty read or edit calls ("You've reached the Figma MCP tool call limit"). A
design round with a hundred frames needs thousands of operations.

The bridge has no such limit, needs no token and no plugin install. It uses one fact: in
the Figma web editor, the plugin API is available as the global `figma` in the page's
JavaScript console, for any file the logged-in user can edit. Whatever a plugin can do,
a script in that console can do.

```
 your shell                         local server                    Figma tab in the bridge's Chrome
 run.sh build ...   writes  ->   .figma-bridge/cmd-main.js   <- long-polled by agent.js
 prints the result  <- reads     .figma-bridge/out/result-main.json  <- POSTed by agent.js
                                 .figma-bridge/out/*.png             <- exports POSTed by scripts
```

- `scripts/bridge/server.py` serves a work directory on `127.0.0.1` and saves whatever
  the tab posts into `out/`. It refuses every browser request that does not come from a
  figma.com page. `curl -s http://127.0.0.1:48765/status` shows which file each channel
  is connected to and when the tab last asked for work.
- `scripts/bridge/agent.js` runs in the tab. It long-polls the server for the next
  command, runs it as the body of an async function, and posts the returned value back.
  There is no timer in that loop, so the tab answers in under a second even when it is in
  the background, where browsers slow timers down to one tick a minute. A script that
  never finishes does not block the next one.
- `scripts/bridge/run.sh` writes a command, waits for the answer and prints it. A command
  takes about 150 ms. With `FIGMA_BRIDGE_FILE=<fileKey>` set, a command refuses to run in
  a tab that has another file open; set it for the whole round.
- `scripts/bridge/connect.sh` starts the bridge's own Chrome when it is not running, opens
  the file in a background window and starts the agent in it (`cdp.mjs`, over the DevTools
  protocol).

## Connect

Requirements: Google Chrome, Python 3 and Node 22 or newer.

The bridge works in a Chrome of its own, never in the user's browser: a separate profile
(`~/.figma-bridge/chrome`, shared by all projects) started beside the user's Chrome with a
DevTools port on `127.0.0.1`. It is started without a window and the window is then opened
in the background, so the app the user is working in keeps the keyboard focus the whole
time. Nothing is clicked or typed, so it needs no Accessibility permission, and Memory
Saver and background throttling are off in that profile, so the tab does not fall asleep.

On Linux a new window takes focus unless the compositor is told otherwise. On Hyprland with
a Lua config (tested on 0.56) `connect.sh` adds a runtime `no_initial_focus` rule for the
bridge's window class `figma-bridge`. Other Linux compositors are not handled.

The user logs in to Figma in that window once. When `connect.sh` exits with code 3 and
says the window has no plugin API, tell the user to switch to the bridge's Chrome (on macOS a
second Chrome icon in the Dock; the file is already open there), log in with an account that can
edit the file, and run `connect.sh` again. Do not bring the window to the front yourself
and do not copy the session from the user's main profile.

```bash
export FIGMA_BRIDGE_DIR="$PWD/.figma-bridge"     # keep it out of git
scripts/bridge/connect.sh "https://www.figma.com/design/<fileKey>/<name>"   # or: connect.sh new
scripts/bridge/run.sh ping
```

`connect.sh` prints the hello message of the tab (`{"ch":"main","fileKey":"…","figma":"object"}`)
when it worked. `"figma":"undefined"` means the tab has no plugin API: view-only access,
the mobile viewer, or the file is still loading.

Without Chrome or Node 22, `connect.sh` prints one loader line. Ask the user to open the
file in their own browser, open the JavaScript console (View > Developer > JavaScript
Console) and paste it once. That is the only manual step; everything after it runs from
your shell.

```js
window.__fb={port:48765,ch:'main'};fetch('http://127.0.0.1:48765/agent.js').then(r=>r.text()).then(t=>(0,eval)(t))
```

What can stop the first connection, and what to do:

| What you see | Cause and fix |
| --- | --- |
| `connect.sh` exits 3: no plugin API | The bridge's window is not logged in, or the account has view access only. The user logs in there once (see above). |
| The agent started but did not reach the local server | Chrome asked whether figma.com may reach the local network and nobody answered. `cdp.mjs` grants that permission itself; if a Chrome version renames it again, the user allows it once in the bridge's window. |
| Pasting by hand: the console says to type `allow pasting` | Chrome's paste protection on a profile that never used the console. Type it once. |
| Pasting by hand: agent starts, `figma` is undefined | View-only access, or DevTools opened with the device toolbar on and a reload gave the mobile viewer. Switch the toolbar off and reload. |

Rules:

- Never take the user's focus. Do not activate, raise or click the bridge's window (no
  `open -a`, no Peekaboo, no AppleScript); to look at the tab, take a screenshot over the
  DevTools port (`Page.captureScreenshot`) or use the `export` recipe.
- `connect.sh` opens a fresh window each time, because an old tab can hold a stale copy of
  the document, and closes the older one of the same file and channel. Windows of other
  channels stay open. Each file needs its own window: Figma exposes the plugin API only in
  a visible tab, so do not stack the bridge's tabs into one window. A channel belongs to the
  tab that connected last: the agent in an older tab on the same channel stops by itself, so
  a command never runs twice.
- Leave the bridge's Chrome running between rounds. If the server stops, the agent
  waits; `run.sh` restarts the server and the tab reconnects without anyone touching the
  keyboard (give the first command after a restart a timeout of a minute or two).
- The user's own browser is not yours: never open, close, reload or type into its tabs.

## Run scripts

```bash
scripts/bridge/run.sh <script.js | recipe> [timeout_s] ['<json args>']
```

A script is the body of an async function. It can `await`, reads its arguments from
`args`, and returns something JSON-serialisable.

```js
// count.js — how many top-level frames does each page have?
await figma.loadAllPagesAsync();
return figma.root.children.map((p) => [p.name, p.children.length]);
```

In the tab you also have:

- `__post(name, body)` saves bytes or text as `out/<name>` (PNG exports, JSON dumps).
- `__get(path)` fetches a file from the work directory (`data/…`) or a recipe.
- `__run(name, args)` runs another recipe and returns its result.
- `fetch('/api/…', { credentials: 'include' })` calls Figma's own web endpoints as the
  logged-in user. That is how `comments` reads every comment thread.

Recipes in `scripts/figma/`:

| Recipe | What it does |
| --- | --- |
| `ping` | File name, key, pages with their sections. Run it first, every time. |
| `build` | Replays a serialised HTML mockup as editable auto-layout layers (see mockup-pipeline.md). |
| `layout` | Shows how a built frame is put together: which boxes are auto layout, with gap and padding. |
| `arrange` | Files frames named `<KEY> · <title>` into lettered sections and lays them out. |
| `export` | Posts frames back as PNG so you can look at what is really in Figma. |
| `note` | Puts an implementation note or an open decision on the canvas, beside a frame. |
| `comments` | Saves every comment thread with its frame and pin offset to `out/comments.json`. |
| `resolve` | Marks comment threads as resolved (ids from `out/comments.json`). |
| `fonts` | Styles Figma has for a family, and text layers with a missing font. |
| `measure` | How wide Figma sets a text, to check that your mockup loads the same font version. |
| `reconnect` | Brings a stale tab back online and proves it by resolving a node. |

Plugin API facts you will need when you write your own scripts:

- Call `await figma.loadAllPagesAsync()` before you touch pages other than the open one.
- Load a font before you change text: `await figma.loadFontAsync(node.fontName)`; for
  mixed text, load every font from `getStyledTextSegments(['fontName'])`.
- Use the async getters (`getNodeByIdAsync`, `setCurrentPageAsync`).
- From the console, `setPluginData` fails (no plugin id) and assigning `figma.root.name`
  does nothing. `setSharedPluginData` works.
- To rename the file, call Figma's web API from the tab (reported working in November 2026,
  not re-verified since; if it fails, ask the user):
  `fetch('/api/files/' + figma.fileKey, {method:'PUT', credentials:'include', headers:{'Content-Type':'application/json','X-CSRF-Bypass':'yes'}, body:JSON.stringify({name})})`
- `figma.createNodeFromSvg`, `figma.createImage(bytes)`, `exportAsync`, sections, pages,
  auto layout and variables all work.
- Prefer the smallest search that works (`findAllWithCriteria({ types: ['TEXT'] })`,
  `page.children`) over `findAll` on a file with thousands of layers.

## Several agents at once

Each agent gets its own channel so commands and results cannot collide:

```bash
FIGMA_BRIDGE_CH=mail scripts/bridge/connect.sh "<file url>"
FIGMA_BRIDGE_CH=mail scripts/bridge/run.sh ping
```

One server and one work directory can carry any number of channels. Only one agent should
arrange or delete on a page at a time. Never give two tabs the same channel: the newer
one takes it over.

## Mistakes that cost real work

- **A delete script with an empty keep-list removed a whole page of frames.** The list
  came from a shell function that passed several names as one word. Guard every script
  that deletes: refuse to run when the keep-list or the match count is implausibly small
  (`if (keep.size < 20) throw …`). `arrange` has `minFrames` for the same reason. Build
  lists in `bash -c` or an array, never from an unquoted variable in zsh.
- **A loose search moved the wrong layer.** `findOne` on "contains this text" matched a
  whole content container. Find the exact text node and walk up to the parent you mean.
- **A short timeout looked like a hang.** A tab that is syncing hundreds of new layers
  answers slowly. Use `run.sh <recipe> 900` for bulk work, and check with a count before
  you arrange.
- **A tab left in the background for hours answered from a stale copy.** New layers were
  missing and `getNodeByIdAsync` failed with "Unable to establish connection to Figma".
  Run `reconnect`, then check that a freshly created node id resolves before you change
  anything.
- **Exporting right after creating an image fill showed an empty rectangle.** Wait for
  the image (`await image.getSizeAsync()`), as `build` does.
- **Local fonts appear in Figma only after the tab is reloaded.** In the browser Figma
  reads local fonts through its font helper; install the font, install the helper, reload
  the tab, connect again. A family may lack the weights your mockup uses (600 and 800 are
  the usual ones); `build` substitutes the nearest heavier style and reports it.

## Safety

- The server listens on `127.0.0.1` only. It answers a browser only for pages of
  figma.com and refuses (403) a request sent by any other website or addressed to another
  host name, so a page open in another tab can neither read the work directory nor write
  a fake result into it. Commands are files: the agent runs whatever is in the command
  file, so the work directory must be writable only by you. Stop the server when the
  round is over.
- The bridge's Chrome has a DevTools port open on `127.0.0.1` and a profile that is logged
  in to Figma. Any program running as the user can drive that tab, which is the same trust
  as the command file above. The profile holds nothing but the Figma login: do not use it
  for other sites, and quit that Chrome when the round is over if the machine is shared.
- `cdp.mjs` lets figma.com reach the local network in that profile only (otherwise Chrome
  asks in a prompt). The user's main profile is not changed.
- You act as the logged-in user in their real files. Work on your own page, never delete
  or move frames you did not create unless asked, and say what you changed.
- Sample data in mockups is fictional. Never copy real customer names, e-mails or numbers
  into a design file that will be shared.

## Other ways in

- **Figma REST API** with a personal access token (`X-Figma-Token`): reads files, renders
  frames to images and reads or posts comments. It cannot create or change layers, so it
  complements the bridge but does not replace it.
- **The official MCP**, when it is available and has quota: its HTML capture also turns a
  page into auto-layout frames. Capture ids are single-use and expire after about two
  hours, captures land on the page that is open in the user's tab, and text comes out a
  little wider than in the browser, so check the export. Use the bridge next to it for
  everything that would burn the call limit: arranging, renaming, bulk fixes, exports and
  comments.
