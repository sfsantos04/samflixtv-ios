#if canImport(AVFoundation)
import Foundation
import AVFoundation

/// Fonte de midia sem servidor nenhum.
///
/// O AVPlayer pede um HLS comum, mas a URL usa um esquema proprio (`samflix://`).
/// Quem responde e este delegate: devolve a playlist viva e os fragmentos ja
/// decifrados, em memoria. Nao abre porta, nao usa rede local, nao depende de
/// servidor — o mesmo caminho que players nativos de IPTV usam.
public final class FonteHLS: NSObject, AVAssetResourceLoaderDelegate {

    public static let esquema = "samflix"

    public struct Trecho {
        public let numero: Int
        public let duracao: Double
        public let dados: Data            // fragmento em claro (moof+mdat)
        public let inicializacao: Data    // init em claro (ftyp+moov)
    }

    private let fila = DispatchQueue(label: "samflix.fonte")
    private var trechos: [Int: Trecho] = [:]
    private var ordem: [Int] = []
    private var duracaoAlvo: Double = 6
    private var aoPedirPlaylist: (() -> Void)?

    /// Avisa quando o player pede a playlist (hora de renovar o manifesto).
    public func quandoPedirPlaylist(_ acao: @escaping () -> Void) {
        fila.sync { aoPedirPlaylist = acao }
    }

    public func publicar(_ t: Trecho) {
        fila.async {
            self.trechos[t.numero] = t
            if !self.ordem.contains(t.numero) { self.ordem.append(t.numero) }
            self.duracaoAlvo = max(self.duracaoAlvo, ceil(t.duracao))
            while self.ordem.count > 24 {
                let velho = self.ordem.removeFirst()
                self.trechos.removeValue(forKey: velho)
            }
        }
    }

    public func limpar() {
        fila.async {
            self.trechos.removeAll()
            self.ordem.removeAll()
            self.duracaoAlvo = 6
        }
    }

    /// URL falsa que o AVPlayer vai pedir; o delegate responde por tras.
    public var urlAsset: URL {
        URL(string: "\(FonteHLS.esquema)://live/canal.m3u8")!
    }

    /// Monta o AVURLAsset com o delegate instalado.
    public func asset() -> AVURLAsset {
        let a = AVURLAsset(url: urlAsset)
        a.resourceLoader.setDelegate(self, queue: fila)
        return a
    }

    // MARK: - playlist

    private func playlist() -> Data {
        var txt = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-PLAYLIST-TYPE:EVENT\n"
        txt += "#EXT-X-TARGETDURATION:\(Int(duracaoAlvo))\n"
        txt += "#EXT-X-MEDIA-SEQUENCE:\(ordem.first ?? 0)\n"
        txt += "#EXT-X-MAP:URI=\"init.m4s\"\n"
        for n in ordem {
            guard let t = trechos[n] else { continue }
            txt += "#EXTINF:\(String(format: "%.3f", t.duracao)),\n"
            txt += "seg\(n).m4s\n"
        }
        return Data(txt.utf8)
    }

    // MARK: - AVAssetResourceLoaderDelegate

    public func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                               shouldWaitForLoadingOfRequestedResource pedido: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = pedido.request.url else {
            pedido.finishLoading(with: NSError(domain: "fonte", code: 1))
            return false
        }
        let nome = url.lastPathComponent

        if nome.hasSuffix(".m3u8") {
            let acao = fila.sync { aoPedirPlaylist }
            acao?()
            responder(pedido, com: playlist(), tipo: "application/vnd.apple.mpegurl")
            return true
        }

        if nome == "init.m4s" {
            let initD = fila.sync { trechos[ordem.last ?? -1]?.inicializacao ?? trechos.values.first?.inicializacao }
            if let d = initD {
                responder(pedido, com: d, tipo: "video/mp4")
            } else {
                pedido.finishLoading(with: NSError(domain: "fonte", code: 2,
                                                  userInfo: [NSLocalizedDescriptionKey: "sem inicializacao"]))
            }
            return true
        }

        if nome.hasPrefix("seg"), let n = Int(nome.dropFirst(3).replacingOccurrences(of: ".m4s", with: "")) {
            let dados = fila.sync { trechos[n]?.dados }
            if let d = dados {
                responder(pedido, com: d, tipo: "video/mp4")
            } else {
                pedido.finishLoading(with: NSError(domain: "fonte", code: 3,
                                                  userInfo: [NSLocalizedDescriptionKey: "trecho \(n) indisponivel"]))
            }
            return true
        }

        pedido.finishLoading(with: NSError(domain: "fonte", code: 4,
                                          userInfo: [NSLocalizedDescriptionKey: "caminho \(nome)"]))
        return true
    }

    private func responder(_ pedido: AVAssetResourceLoadingRequest, com dados: Data, tipo: String) {
        if let info = pedido.contentInformationRequest {
            info.contentType = tipo
            info.contentLength = Int64(dados.count)
            info.isByteRangeAccessSupported = true
        }
        var fatia = dados
        if let faixa = pedido.dataRequest?.requestedOffset, faixa > 0 {
            let ini = Int(faixa)
            if ini < dados.count { fatia = dados.subdata(in: ini..<dados.count) }
        }
        if let pedidoDados = pedido.dataRequest {
            let limite = pedidoDados.requestedLength > 0 ? min(pedidoDados.requestedLength, fatia.count) : fatia.count
            pedidoDados.respond(with: fatia.prefix(limite))
        }
        pedido.finishLoading()
    }
}
#endif
