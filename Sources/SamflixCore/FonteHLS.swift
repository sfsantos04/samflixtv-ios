#if canImport(AVFoundation)
import Foundation
import AVFoundation

/// Fonte de midia sem servidor nenhum.
///
/// O AVPlayer pede um HLS com esquema proprio (`samflix://`) e este delegate
/// responde em memoria: playlist mestre, duas playlists (video e audio) e os
/// fragmentos ja decifrados. Nenhuma porta aberta, nada escutando na rede.
public final class FonteHLS: NSObject, AVAssetResourceLoaderDelegate {

    public static let esquema = "samflix"

    public struct Trecho {
        public let numero: Int
        public let duracao: Double
        public let dados: Data
    }

    public struct Faixa {
        var trechos: [Int: Trecho] = [:]
        var ordem: [Int] = []
        var inicializacao = Data()
        var duracao: Double = 6
        var largura: Int = 0        // banda para a playlist mestre
    }

    // A fila do delegate NAO pode ser a mesma usada com sync: o delegate roda
    // nela e o sync esperaria por ela mesma (deadlock -> o iOS mata o app).
    private let filaDelegate = DispatchQueue(label: "samflix.fonte.delegate")
    private let trava = NSLock()
    private var video = Faixa()
    private var audio = Faixa()
    private var aoPedirPlaylist: (() -> Void)?
    public var aoEvento: ((String) -> Void)?

    public func quandoPedirPlaylist(_ acao: @escaping () -> Void) {
        trava.lock(); aoPedirPlaylist = acao; trava.unlock()
    }

    public func definirInicializacao(video v: Data, larguraVideo: Int, audio a: Data?, larguraAudio: Int) {
        trava.lock()
        defer { trava.unlock() }
        video.inicializacao = v
        video.largura = larguraVideo
        if let a = a {
            audio.inicializacao = a
            audio.largura = larguraAudio
        }
    }

    public func publicarVideo(_ t: Trecho) {
        trava.lock(); defer { trava.unlock() }
        video.trechos[t.numero] = t
        if !video.ordem.contains(t.numero) { video.ordem.append(t.numero) }
        video.duracao = max(video.duracao, ceil(t.duracao))
        while video.ordem.count > 24 {
            let velho = video.ordem.removeFirst()
            video.trechos.removeValue(forKey: velho)
        }
    }

    public func publicarAudio(_ t: Trecho) {
        trava.lock(); defer { trava.unlock() }
        audio.trechos[t.numero] = t
        if !audio.ordem.contains(t.numero) { audio.ordem.append(t.numero) }
        audio.duracao = max(audio.duracao, ceil(t.duracao))
        while audio.ordem.count > 24 {
            let velho = audio.ordem.removeFirst()
            audio.trechos.removeValue(forKey: velho)
        }
    }

    public func limpar() {
        trava.lock(); defer { trava.unlock() }
        video = Faixa()
        audio = Faixa()
    }

    public var urlAsset: URL { URL(string: "\(FonteHLS.esquema)://live/canal.m3u8")! }

    public func asset() -> AVURLAsset {
        let a = AVURLAsset(url: urlAsset)
        a.resourceLoader.setDelegate(self, queue: filaDelegate)
        return a
    }

    // MARK: - playlists

    private func mestre() -> Data {
        let temAudio = !audio.inicializacao.isEmpty
        var txt = "#EXTM3U\n#EXT-X-VERSION:7\n"
        if temAudio {
            txt += "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aud\",NAME=\"Audio\",DEFAULT=YES,AUTOSELECT=YES,URI=\"audio.m3u8\"\n"
        }
        let banda = max(1, video.largura + (temAudio ? audio.largura : 0))
        txt += "#EXT-X-STREAM-INF:BANDWIDTH=\(banda)"
        if temAudio { txt += ",AUDIO=\"aud\"" }
        txt += "\nvideo.m3u8\n"
        return Data(txt.utf8)
    }

    private func playlist(_ f: Faixa, initNome: String, prefixo: String) -> Data {
        var txt = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-PLAYLIST-TYPE:EVENT\n"
        txt += "#EXT-X-TARGETDURATION:\(Int(f.duracao))\n"
        txt += "#EXT-X-MEDIA-SEQUENCE:\(f.ordem.first ?? 0)\n"
        txt += "#EXT-X-MAP:URI=\"\(initNome)\"\n"
        for n in f.ordem {
            guard let t = f.trechos[n] else { continue }
            txt += "#EXTINF:\(String(format: "%.3f", t.duracao)),\n"
            txt += "\(prefixo)\(n).m4s\n"
        }
        return Data(txt.utf8)
    }

    // MARK: - delegate

    public func resourceLoader(_ rl: AVAssetResourceLoader,
                               shouldWaitForLoadingOfRequestedResource pedido: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = pedido.request.url else {
            pedido.finishLoading(with: NSError(domain: "fonte", code: 1)); return false
        }
        let nome = url.lastPathComponent

        trava.lock()
        let resposta: (Data, String)? = {
            switch nome {
            case "canal.m3u8":
                return (mestre(), "application/vnd.apple.mpegurl")
            case "video.m3u8":
                return (playlist(video, initNome: "vinit.m4s", prefixo: "seg"), "application/vnd.apple.mpegurl")
            case "audio.m3u8":
                return (playlist(audio, initNome: "ainit.m4s", prefixo: "aseg"), "application/vnd.apple.mpegurl")
            case "vinit.m4s":
                return video.inicializacao.isEmpty ? nil : (video.inicializacao, "video/mp4")
            case "ainit.m4s":
                return audio.inicializacao.isEmpty ? nil : (audio.inicializacao, "video/mp4")
            default:
                if nome.hasPrefix("aseg"), let n = Int(nome.dropFirst(4).replacingOccurrences(of: ".m4s", with: "")),
                   let t = audio.trechos[n] {
                    return (t.dados, "video/mp4")
                }
                if nome.hasPrefix("seg"), let n = Int(nome.dropFirst(3).replacingOccurrences(of: ".m4s", with: "")),
                   let t = video.trechos[n] {
                    return (t.dados, "video/mp4")
                }
                return nil
            }
        }()
        trava.unlock()

        if let aviso = self.aoEvento { aviso("pediu \(nome)") }

        guard let (dados, tipo) = resposta else {
            pedido.finishLoading(with: NSError(domain: "fonte", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "\(nome) indisponivel"]))
            return true
        }
        responder(pedido, com: dados, tipo: tipo)
        return true
    }

    private func responder(_ pedido: AVAssetResourceLoadingRequest, com dados: Data, tipo: String) {
        if let info = pedido.contentInformationRequest {
            info.contentType = tipo
            info.contentLength = Int64(dados.count)
            info.isByteRangeAccessSupported = true
        }
        var fatia = dados
        if let desloc = pedido.dataRequest?.requestedOffset, desloc > 0, Int(desloc) < dados.count {
            fatia = dados.subdata(in: Int(desloc)..<dados.count)
        }
        if let pedidoDados = pedido.dataRequest {
            let limite = pedidoDados.requestedLength > 0 ? min(pedidoDados.requestedLength, fatia.count) : fatia.count
            pedidoDados.respond(with: fatia.prefix(limite))
        }
        pedido.finishLoading()
    }
}
#endif
