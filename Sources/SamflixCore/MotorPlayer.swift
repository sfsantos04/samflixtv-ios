#if canImport(AVFoundation)
import Foundation
import AVFoundation
import Combine

/// Motor de reproducao do SamflixTV no aparelho.
///
/// Fluxo: bridge entrega manifesto + chave -> o manifesto aponta para o CDN ->
/// cada fragmento e baixado do CDN, decifrado aqui (CENC/ClearKey) e publicado
/// num AVAssetResourceLoader -> o AVPlayer recebe os trechos em memoria, sem porta.
@MainActor
public final class MotorPlayer: ObservableObject {

    public struct RespostaPlay: Decodable {
        public let ok: Bool
        public let url_ck: String?
        public let lic: String?
        public let tipo: String?
        public let driver: String?
    }

    public struct ChaveClearKey: Decodable {
        struct K: Decodable { let kty: String; let kid: String; let k: String }
        let keys: [K]
    }

    @Published public private(set) var estado = "parado"
    @Published public private(set) var qualidade = "-"
    @Published public private(set) var atrasoSegundos = 0
    @Published public private(set) var erro: String?
    @Published public private(set) var urlLocal: URL?

    public let player = AVPlayer()

    /// Mesmo agente do app da operadora: o CDN recusa outros.
    static let ua = "com.tid.enjoy/26.1.100 (Linux;Android 7.1.2) AndroidXMedia3/1.7.1"

    private let fonte = FonteHLS()
    private var tarefa: Task<Void, Never>?
    private var base: URL
    private var pid: String = ""
    private var mpd: MPD?
    private var representacao: MPD.Representacao?
    private var chave: Data?
    private var inicializacao: Data?
    private var ultimoPublicado = -1

    public init(bridge: URL) {
        self.base = bridge
        player.automaticallyWaitsToMinimizeStalling = true
    }

    /// Troca o endereco do bridge sem reiniciar o app.
    public func trocarBridge(_ url: URL) {
        fechar()
        base = url
    }

    public func abrir(pid: String) {
        fechar()
        self.pid = pid
        tarefa = Task { await laco(pid: pid) }
    }

    public func fechar() {
        tarefa?.cancel(); tarefa = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        fonte.limpar()
        estado = "parado"
        ultimoPublicado = -1
        mpd = nil
        chave = nil
        inicializacao = nil
    }

    // MARK: - laco principal

    private func laco(pid: String) async {
        do {
            estado = "pedindo o canal"
            // query tem que ser query: appendingPathComponent escaparia o "?"
            var partes = URLComponents(url: base.appendingPathComponent("play"),
                                       resolvingAgainstBaseURL: false)
            partes?.queryItems = [URLQueryItem(name: "pid", value: pid)]
            guard let urlPlay = partes?.url else {
                throw NSError(domain: "motor", code: 9,
                              userInfo: [NSLocalizedDescriptionKey: "nao montou a url de /play"])
            }
            let play: RespostaPlay = try await getJSON(urlPlay)
            guard let caminhoManifesto = play.url_ck, let caminhoLic = play.lic else {
                throw NSError(domain: "motor", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "bridge sem url_ck/lic"])
            }
            estado = "pegando a chave"
            chave = try await pegaChave(base.appendingPathComponent(caminhoLic.trimmingCharacters(in: CharacterSet(charactersIn: "/"))))

            let urlManifesto = base.appendingPathComponent(caminhoManifesto.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
            var relogio = Date.distantPast

            while !Task.isCancelled {
                if Date().timeIntervalSince(relogio) > 3 {
                    relogio = Date()
                    let xml = try await baixa(urlManifesto)
                    let novo = try MPD.parse(xml)
                    mpd = novo
                    if representacao == nil { representacao = novo.melhorVideo }
                    if inicializacao == nil {
                        inicializacao = try await baixaInicializacao(novo, rep: representacao)
                        // sem servidor: o AVPlayer usa o esquema samflix:// e o
                        // delegate entrega playlist e fragmentos decifrados
                        let asset = fonte.asset()
                        urlLocal = asset.url
                        player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
                        player.play()
                    }
                }
                guard let m = mpd, let rep = representacao, let chave = chave,
                      let initD = inicializacao else { break }

                // publica os trechos novos que ja existem no manifesto
                let disponiveis = m.segmentos.suffix(8)
                for seg in disponiveis where seg.t > ultimoPublicado {
                    guard let u = m.urlFragmento(rep, t: seg.t) else { continue }
                    do {
                        let cifrado = try await baixa(u)
                        let claro = try CENC.decifra(initSegment: initD, segmento: cifrado, chave: chave)
                        fonte.publicar(.init(numero: seg.t, duracao: seg.d,
                                                dados: claro, inicializacao: initD))
                        ultimoPublicado = seg.t
                        estado = "tocando"
                        qualidade = rep.rotulo
                    } catch {
                        // segmento isolado pode falhar (borda do CDN): segue o laco
                        continue
                    }
                }
                atualizaAtraso()
                try await Task.sleep(nanoseconds: UInt64(max(1.0, m.duracaoSegmento) * 1_000_000_000))
            }
        } catch {
            erro = (error as NSError).localizedDescription
            estado = "erro"
        }
    }

    private func atualizaAtraso() {
        guard let m = mpd, let ultimo = m.ultimoTempo else { return }
        let atual = ultimoPublicado > 0 ? ultimoPublicado : ultimo
        let diferenca = Double(ultimo - atual)
        let escala = Double(m.timescale)
        let segundos = diferenca / escala
        atrasoSegundos = segundos > 0 ? Int(segundos) : 0
    }

    // MARK: - rede

    private func baixaInicializacao(_ m: MPD, rep: MPD.Representacao?) async throws -> Data {
        // o CDN ja publica a inicializacao no SegmentTemplate; se nao houver,
        // usa o primeiro segmento como init (ftyp+moov) quando ele existir.
        if let base = m.baseURL, let tmpl = m.template, let r = rep {
            let alvo = tmpl
                .replacingOccurrences(of: "$RepresentationID$", with: r.id)
                .replacingOccurrences(of: "$Bandwidth$", with: String(r.bandwidth))
                .replacingOccurrences(of: "$Time$", with: "0")
            if let u = URL(string: alvo, relativeTo: base)?.absoluteURL {
                if let d = try? await baixa(u) { return d }
            }
        }
        throw NSError(domain: "motor", code: 3, userInfo: [NSLocalizedDescriptionKey: "sem segmento de inicializacao"])
    }

    private func pegaChave(_ url: URL) async throws -> Data {
        let dados = try await baixa(url)
        let lic = try JSONDecoder().decode(ChaveClearKey.self, from: dados)
        guard let k = lic.keys.first?.k else {
            throw NSError(domain: "motor", code: 4, userInfo: [NSLocalizedDescriptionKey: "licenca sem chave"])
        }
        guard let d = Data(base64Url: k), d.count == 16 else {
            throw NSError(domain: "motor", code: 5, userInfo: [NSLocalizedDescriptionKey: "chave invalida"])
        }
        return d
    }

    private func baixa(_ url: URL) async throws -> Data {
        var pedido = URLRequest(url: url)
        pedido.timeoutInterval = 20
        // o CDN da operadora exige os mesmos cabecalhos do app oficial
        pedido.setValue(MotorPlayer.ua, forHTTPHeaderField: "User-Agent")
        pedido.setValue("https://www.vivotv.com.br", forHTTPHeaderField: "Origin")
        pedido.setValue("https://www.vivotv.com.br/", forHTTPHeaderField: "Referer")
        let (d, r) = try await URLSession.shared.data(for: pedido)
        if let h = r as? HTTPURLResponse, h.statusCode >= 400 {
            throw NSError(domain: "motor", code: h.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "HTTP \(h.statusCode) em \(url.path)\(url.query.map { "?" + $0 } ?? "")"])
        }
        return d
    }

    private func getJSON<T: Decodable>(_ url: URL) async throws -> T {
        let d = try await baixa(url)
        return try JSONDecoder().decode(T.self, from: d)
    }
}

public extension Data {
    /// base64url -> Data (ClearKey usa base64url sem padding)
    init?(base64Url s: String) {
        var t = s.replacingOccurrences(of: "-", with: "+")
                 .replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t.append("=") }
        self.init(base64Encoded: t)
    }
}
#endif
