#if canImport(Network)
import Foundation
import Network

/// Servidor HTTP de loopback que entrega ao AVPlayer o que ele nao sabe buscar:
/// um HLS de fragmentos fMP4 ja decifrados.
public final class ServidorLocal {

    public struct Trecho {
        public let numero: Int
        public let duracao: Double
        public let dados: Data            // fragmento em claro (moof+mdat)
        public let inicializacao: Data    // init em claro (ftyp+moov)
    }

    private let fila = DispatchQueue(label: "samflix.servidor")
    private var listener: NWListener?
    private var conexoes: [NWConnection] = []
    private var trechos: [Int: Trecho] = [:]
    private var ordem: [Int] = []
    private var alvo = ""
    private(set) public var porta: UInt16 = 0

    public init() {}

    /// Sobe o servidor em 127.0.0.1 numa porta livre e devolve a URL do HLS.
    public func subir() throws -> URL {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        let l = try NWListener(using: params, on: .any)
        let espera = DispatchSemaphore(value: 0)
        var erro: Error?
        l.stateUpdateHandler = { estado in
            switch estado {
            case .ready:
                if let p = l.port?.rawValue { self.porta = p }
                espera.signal()
            case .failed(let e):
                erro = e
                espera.signal()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.atende(c) }
        l.start(queue: fila)
        _ = espera.wait(timeout: .now() + 5)
        if let e = erro { throw e }
        guard porta > 0 else { throw NSError(domain: "servidor", code: 1) }
        alvo = "http://127.0.0.1:\(porta)/live.m3u8"
        guard let u = URL(string: alvo) else { throw NSError(domain: "servidor", code: 2) }
        return u
    }

    public func parar() {
        listener?.cancel()
        listener = nil
        fila.sync {
            for c in conexoes { c.cancel() }
            conexoes.removeAll()
            trechos.removeAll()
            ordem.removeAll()
        }
    }

    /// Publica um trecho novo; a playlist passa a incluir os ultimos 6.
    public func publicar(_ t: Trecho) {
        fila.async {
            self.trechos[t.numero] = t
            if !self.ordem.contains(t.numero) { self.ordem.append(t.numero) }
            while self.ordem.count > 24 {
                let velho = self.ordem.removeFirst()
                self.trechos.removeValue(forKey: velho)
            }
        }
    }

    // MARK: - HTTP minimo

    private func atende(_ c: NWConnection) {
        conexoes.append(c)
        c.stateUpdateHandler = { [weak self] e in
            if case .failed = e { self?.conexoes.removeAll { $0 === c } }
        }
        c.start(queue: fila)
        c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] dados, _, _, _ in
            guard let self = self, let dados = dados,
                  let texto = String(data: dados, encoding: .utf8) else { return }
            let linha = texto.split(separator: "\r\n").first.map(String.init) ?? ""
            let partes = linha.split(separator: " ")
            let caminho = partes.count > 1 ? String(partes[1]) : "/"
            let (corpo, tipo) = self.responde(caminho: caminho)
            let cabecalho = "HTTP/1.1 200 OK\r\nContent-Type: \(tipo)\r\n" +
                "Content-Length: \(corpo.count)\r\nAccess-Control-Allow-Origin: *\r\n" +
                "Cache-Control: no-cache\r\nConnection: close\r\n\r\n"
            var pacote = Data(cabecalho.utf8)
            pacote.append(corpo)
            c.send(content: pacote, completion: .contentProcessed { _ in c.cancel() })
        }
    }

    private func responde(caminho: String) -> (Data, String) {
        let partes = caminho.split(separator: "/").map(String.init)

        if caminho.hasSuffix(".m3u8") {
            var txt = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-PLAYLIST-TYPE:EVENT\n"
            txt += "#EXT-X-TARGETDURATION:\(Int(ceil(trechos.values.map { $0.duracao }.max() ?? 6)))\n"
            txt += "#EXT-X-MEDIA-SEQUENCE:\(ordem.first ?? 0)\n"
            txt += "#EXT-X-MAP:URI=\"init.m4s\"\n"
            for n in ordem {
                guard let t = trechos[n] else { continue }
                txt += "#EXTINF:\(String(format: "%.3f", t.duracao)),\n"
                txt += "seg\(n).m4s\n"
            }
            return (Data(txt.utf8), "application/vnd.apple.mpegurl")
        }

        if caminho.contains("init.m4s") {
            let initDados = trechos[ordem.last ?? -1]?.inicializacao
                ?? trechos.values.first?.inicializacao ?? Data()
            return (initDados, "video/mp4")
        }

        if partes.count == 1, partes[0].hasPrefix("seg"), let n = Int(partes[0].dropFirst(3).replacingOccurrences(of: ".m4s", with: "")) {
            if let t = trechos[n] {
                // so o fragmento: a inicializacao vem uma vez pelo EXT-X-MAP
                return (t.dados, "video/mp4")
            }
        }
        return (Data(), "application/octet-stream")
    }
}
#endif
