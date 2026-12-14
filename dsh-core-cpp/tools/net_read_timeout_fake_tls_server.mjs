#!/usr/bin/env node
/**
 * Fake TLS peer for tools/net_read_timeout_probe.cc.
 *
 * Why Node: the probe must exercise the real TLS path of net_posix.cc (dlopen'd
 * system libssl), and this machine has no host C++ TLS stack. Node's node:tls is
 * an independent TLS implementation, so a green probe means the kernel's TLS
 * read path works against a real peer — not against a mock.
 *
 * Modes (the probe asserts the matching timeline):
 *   silent             accept, complete the handshake, send nothing, stay open.
 *   residual           same as silent; used by the probe's 旧路径-vs-新路径 resource
 *                      comparison (it needs a peer that never speaks).
 *   close              handshake, then close ~100ms later.
 *   late               handshake, then send "late-tls" after ~400ms.
 *   late-after-timeout handshake, send nothing for ~900ms (the probe times out at
 *                      500ms), then send "late-after-timeout-tls" and hold.
 *
 * Usage: node net_read_timeout_fake_tls_server.mjs <mode> <port>
 * Prints "READY <port>" once listening (the probe is started afterwards by the
 * build script, which waits for this line).
 */
import { readFileSync } from 'node:fs'
import { createServer } from 'node:tls'

const mode = process.argv[2] ?? 'silent'
const port = Number(process.argv[3] ?? 17171)
const keyPath = process.argv[4]
const certPath = process.argv[5]
if (keyPath === undefined || certPath === undefined) {
  console.error('usage: net_read_timeout_fake_tls_server.mjs <mode> <port> <key.pem> <cert.pem>')
  process.exit(2)
}

const server = createServer(
  { key: readFileSync(keyPath), cert: readFileSync(certPath) },
  socket => {
    console.log('accepted proto=' + String(socket.getProtocol()))
    socket.on('error', e => console.log('socket error: ' + e.message))
    if (mode === 'silent' || mode === 'residual') return
    if (mode === 'close') {
      setTimeout(() => socket.end(), 100)
      return
    }
    if (mode === 'late') {
      setTimeout(() => socket.write('late-tls'), 400)
      return
    }
    if (mode === 'late-after-timeout') {
      setTimeout(() => socket.write('late-after-timeout-tls'), 900)
      return
    }
    console.log('unknown mode: ' + mode)
    socket.end()
  },
)

server.listen(port, '127.0.0.1', () => {
  console.log('READY ' + server.address().port)
})
