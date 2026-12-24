import Foundation
import SkySheetMCPKit

// MARK: - skyfolio-mcp：Claude Code 启动的那个小程序（设计第三节、9.1 节）
//
// Claude Code 按配置把它当子进程启动，从它的 stdin 写 MCP 消息、从 stdout 读回答（一行一条 JSON）。
// 它自己几乎什么都不做：握手和工具清单当场回（不为了列清单把 App 拉起来），工具调用转给正在运行的 SkySheet
// （没开就在后台拉起来）。从 SrtFlow 搬来。
//
// **stdout 只许写 MCP 消息**：任何调试输出都会被客户端当成坏消息。要打日志写 stderr。

signal(SIGPIPE, SIG_IGN)

let connection = AppConnection.locate()
let core = MCPServerCore(serverVersion: connection.appVersion)
let outputLock = NSLock()
let inFlight = DispatchGroup()
let callQueue = DispatchQueue(label: "skyfolio-mcp.calls", attributes: .concurrent)

/// 写一条消息到 stdout。多条工具调用同时回来时要排队写，一行不许被另一行插进来。
func send(_ message: JSONValue) {
    guard var data = try? message.encodedData() else { return }
    data.append(0x0A)
    outputLock.lock()
    FileHandle.standardOutput.write(data)
    outputLock.unlock()
}

/// 处理一条消息；工具调用放到后台去问 App，别的当场回。返回当场能给的回答（批量请求要攒起来）。
func process(_ message: JSONValue, waitForTools: Bool) -> JSONValue? {
    switch core.handle(message) {
    case .reply(let reply):
        return reply
    case .none:
        return nil
    case .callTool(let call):
        if waitForTools {
            let result = connection.call(tool: call.name.rawValue, arguments: call.arguments, client: call.client)
            return core.toolCallResponse(for: call, result: result)
        }
        inFlight.enter()
        callQueue.async {
            let result = connection.call(tool: call.name.rawValue, arguments: call.arguments, client: call.client)
            send(core.toolCallResponse(for: call, result: result))
            inFlight.leave()
        }
        return nil
    }
}

var input = BoundedLineReader(descriptor: STDIN_FILENO)
while let next = input.next() {
    guard case .line(let data) = next else {
        send(MCPServerCore.error(id: .null, code: -32600, message: "Message is too large"))
        continue
    }
    guard !data.allSatisfy({ $0 == 0x20 || (0x09...0x0D).contains($0) }) else { continue }
    guard let message = try? JSONValue.decode(data) else {
        send(MCPServerCore.error(id: .null, code: -32700, message: "Parse error"))
        continue
    }
    if case .array(let batch) = message {
        // 老版本协议允许一次发一批。少见，按顺序一条条做完再一起回。
        let replies = batch.compactMap { process($0, waitForTools: true) }
        if !replies.isEmpty { send(.array(replies)) }
    } else if let reply = process(message, waitForTools: false) {
        send(reply)
    }
}

// 客户端关了 stdin：把还在路上的调用做完再退，免得 App 做完了、回答却没人收。
_ = inFlight.wait(timeout: .now() + 120)
