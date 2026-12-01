# MCP reference-server compatibility

`MCPReferenceServerLiveTests` exercises the independently installed
[`@modelcontextprotocol/server-everything`](https://github.com/modelcontextprotocol/servers/tree/main/src/everything)
server over stdio and loopback Streamable HTTP. It is opt-in: without both
paths below, the three tests are skipped and do not launch a process.

Install the reference server in a disposable directory using Node.js 24 or
newer. For example, use `npm install --ignore-scripts` in that directory and
pin the version being validated. Then run:

```sh
FILICON_MCP_REFERENCE_NODE="$(command -v node)" \
FILICON_MCP_REFERENCE_SERVER="/absolute/path/to/node_modules/@modelcontextprotocol/server-everything/dist/index.js" \
swift test --no-parallel --filter MCPReferenceServerLiveTests
```

The HTTP server binds only `127.0.0.1` on an operating-system-selected port;
the tests use temporary working directories and pass a minimal environment to
the server. They do not configure a real account or use credentials. They
check discovery, an echo tool, a dynamic resource, a prompt, argument
completion, form rejection, service configuration removal, and the modern
HTTP parameter header. For the legacy stdio case, a test-only proxy rejects
the modern discovery probe so the reference server receives the legacy
initialization directly. Modern HTTP and stdio checks also run a task through
Filicon's client and service, including a declined form and the final tool
result. A separate test-only HTTP exchange checks creation, polling, form
update and cooperative cancellation directly against the reference server.

On 2026-11-18 these checks passed with reference server 2.3.0 and Node.js
24.22.3. Tasks are enabled only when the server advertises the extension and
the transport can enforce authorization and connection retirement at each
handoff. Polling honors the server's suggested interval with a 250 ms floor;
the current in-memory call has a ten-minute deadline and does not resume after
an application restart. Form and URL elicitation use the existing interaction
handler; other server-to-client task requests are rejected. Cancellation is
cooperative, and an interrupted task's remote outcome may remain unknown.
The app carries that uncertainty through cancellation and cleanup using a
host-generated typed error; cancellation before a remote task may have started
or remote server text alone does not create that signal. Synthetic tests use the
real MCP client,
approval flows and Stop actions for both direct and group conversations. They
verify the app's displayed-error state, separate storage failures, cancellation
of the caller, and suppression of old notices after account, conversation or
group membership changes, including a membership change and restoration. A
group does not start another member after an uncertain remote action. A
higher-priority interruption retains that uncertainty instead of converting it
to an automatically replayable group-member interruption. Separate synthetic
mailbox tests verify a typed unknown outcome survives existing publications,
terminal stop races and reload; untrusted provider prose cannot create it. A
delegated group propagates that outcome to its originating execution. Tests also
cover both cancellation and actual timeouts while a host tool is being cleaned
up; the timer cannot replace an unknown outcome with ordinary cancellation.
An account-generation fence is checked atomically when recording a late mailbox
outcome: synthetic app tests cover Stop, account change and switching back,
including reload from the mailbox store. Delegated destination groups save an
explicit unknown-outcome notice under the original account and membership
fences; synthetic app tests cover Stop, account and membership changes,
membership restoration, failed persistence and reload.
The originating direct chat also preserves the trusted unsaved-state flag when
an unknown outcome is propagated to it. Synthetic provider tests exercise both
values; they do not constitute a real remote-service or native UI test.

The same typed warning now covers ordinary modern and legacy `tools/call`
requests interrupted by cancellation or timeout while a response is still
outstanding, including servers without the optional task extension. It is
conservative from immediately before transport handoff; it is not proof the
server received the call. After a response is received, waiting for a URL or
form answer does not itself count as an outstanding request; a new authorized
retry marks the boundary again. Synthetic guarded-transport and actual app
model tests cover both protocol modes, ordinary timeout, revoked retries and
no task-cancel request for a plain call. A lost network connection, unavailable
network, failed connection, network timeout or exited stdio process during an
outstanding tool request also gives a typed unknown-outcome warning and retires
the failed connection. Explicit server RPC errors retain their classification.
Synthetic transport, service and app-model tests cover network loss, process
exit, connection retirement and server RPC errors. For an already-created MCP
task, a network loss or stdio process exit while polling also retains the typed
unknown outcome, rather than degrading it to server-provided error text; an
isolated App model test checks that the warning reaches the originating chat.
Other transport failures,
real remote servers and native on-screen presentation require separate verification.

Sending `tasks/cancel` remains best-effort and subject to the original
authorization and connection fences; it does not prove that the remote server
stopped or rolled back its work. Mailbox and delegated tests use synthetic
tools and do not establish real MCP transport behavior in those routes.
Native presentation and a real remote service still need end-to-end
verification. If final conversation state cannot be saved after cancellation,
the warning is an in-memory notice and is not guaranteed to survive an
application restart.
This local reference server does not substitute for acceptance against actual
user accounts, remote services, or a signed application running in a clean
macOS environment.

## 工作狀態回覆異常（2026-11-18）

已建立的 MCP 工作在查詢期間若出現不符協定的狀態資料，例如任務識別變更或已回覆的輸入要求內容變動，客戶端無法確知遠端工作是否仍在執行。這些情境現在以固定的 typed unknown outcome 傳遞，停用該連線，並沿用應用程式既有的提示與防止自動重試護欄；遠端提供的識別或內容不會被拿來偽裝此提示。這不代表所有無效的初始回覆或真實 MCP 服務已完成驗證。隔離合成測試涵蓋 client、service 連線退役、App model 與排程器。

2026-11-18 補充：工具呼叫的初始回覆若意外回傳未宣告的工作，或工作識別等建立資料無效，也以相同的 typed unknown outcome 中止並退役連線；不輪詢或取消無法驗證的識別。合成測試涵蓋未宣告工作和無效識別、App 提示、單次呼叫及連線退役。此補強不代表所有格式異常、傳輸或真實服務均已驗收。
