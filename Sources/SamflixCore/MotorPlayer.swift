#if canImport(AVFoundation)
import Foundation
import AVFoundation
import Combine

/// Motor de reproducao do SamflixTV no aparelho.
///
/// O bridge entrega o manifesto e a chave; o CDN entrega os fragmentos cifrados;
/// cada fragmento e decifrado aqui (CENC/ClearKey) e publicado no AVPlayer por um
/// AVAssetResourceLoader — sem servidor local, sem porta aberta.
/// Video e audio sao faixas DASH separadas e sao tratados assim.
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
    private var mpd: MPD?
    private var repVideo: MPD.Representacao?
    private var repAudio: MPD.Representacao?
    private var initVideo: Data?
    private var initAudio: Data?
    private var ultimoVideo = -1
    private var ultimoAudio = -1
    private var chave: Data?
    private var observers = Set<AnyCancellable>()
    private var itemCriado = false
    @Published public private(set) var trilha: [String] = []
    @Published public private(set) var pedidosAoPlayer = 0

    public init(bridge: URL) {
        self.base = bridge
        player.automaticallyWaitsToMinimizeStalling = true
        fonte.aoEvento = { [weak self] msg in
            guard let self = self else { return }
            Task { @MainActor in
                self.pedidosAoPlayer += 1
                self.anota(msg)
            }
        }
    }

    private func anota(_ texto: String) {
        trilha.append(texto)
        if trilha.count > 26 { trilha.removeFirst() }
    }

    public func trocarBridge(_ url: URL) {
        // mesma URL nao deve derrubar a reproducao em andamento
        if url.absoluteString == base.absoluteString { return }
        fechar("trocarBridge")
        base = url
    }

    /// Chamado pelo `.task` da tela: o SwiftUI agenda e cancela por nos.
    public func tocar(_ pid: String) async {
        anota("tocar(\(pid))")
        fechar("tocar")
        await laco(pid: pid)
    }

    public func abrir(pid: String) {
        anota("abrir(\(pid))")
        tarefa = Task { @MainActor in await self.tocar(pid) }
    }

    public func fechar(_ motivo: String = "sem motivo") {
        anota("fechar(\(motivo))")
        tarefa?.cancel(); tarefa = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        fonte.limpar()
        estado = "parado"
        mpd = nil
        repVideo = nil
        repAudio = nil
        initVideo = nil
        initAudio = nil
        ultimoVideo = -1
        ultimoAudio = -1
        itemCriado = false
        chave = nil
        erro = nil
        observers.removeAll()
    }

    // MARK: - laco principal

    private func laco(pid: String) async {
        anota("laco iniciou")
        do {
            estado = "pedindo o canal"
            anota("passo 1: pedindo /play")
            var partes = URLComponents(url: base.appendingPathComponent("play"),
                                       resolvingAgainstBaseURL: false)
            partes?.queryItems = [URLQueryItem(name: "pid", value: pid)]
            guard let urlPlay = partes?.url else {
                throw NSError(domain: "motor", code: 9,
                              userInfo: [NSLocalizedDescriptionKey: "nao montou a url de /play"])
            }
            let play: RespostaPlay = try await getJSON(urlPlay)
            anota("passo 2: play ok, ck=\(play.url_ck != nil)")
            guard let caminhoManifesto = play.url_ck, let caminhoLic = play.lic else {
                throw NSError(domain: "motor", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "bridge sem url_ck/lic"])
            }

            estado = "pegando a chave"
            anota("passo 3: pedindo a chave")
            chave = try await pegaChave(relativo(caminhoLic))
            anota("passo 4: chave ok")
            let urlManifesto = relativo(caminhoManifesto)

            var relogio = Date.distantPast
            while !Task.isCancelled {
                if Date().timeIntervalSince(relogio) > 3 {
                    relogio = Date()
                    anota("passo 5: baixando manifesto")
                    let bruto = try await baixa(urlManifesto)
                    let novo = try MPD.parse(bruto)
                    anota("passo 6: manifesto \(bruto.count) B, \(novo.segmentos.count) segmentos, \(novo.representacoes.count) faixas")
                    mpd = novo
                    if repVideo == nil {
                        repVideo = novo.melhorVideo
                        repAudio = novo.melhorAudio
                    }
                    if initVideo == nil {
                        anota("passo 7: baixando init")
                        try await preparaInicializacoes(novo)
                    }
                }
                guard let m = mpd, let repV = repVideo, let key = chave, let iv = initVideo else {
                    anota("parou: falta \(mpd == nil ? "manifesto " : "")\(repVideo == nil ? "video " : "")\(chave == nil ? "chave " : "")\(initVideo == nil ? "init" : "")")
                    break
                }

                // video e audio em pares: o player monta no primeiro par, nao no
                // fim da fila (antes esperava os 8 de video e o usuario saia)
                let vSegs = Array(m.segmentos.filter { $0.t > ultimoVideo }.suffix(6))
                let aSegs = Array(((repAudio?.timeline) ?? []).filter { $0.t > ultimoAudio }.suffix(6))
                for (i, seg) in vSegs.enumerated() {
                    do {
                        let claro = try await baixaEDecifra(m, repV, seg.t, iv, key)
                        fonte.publicarVideo(.init(numero: seg.t, duracao: seg.d, dados: claro))
                        ultimoVideo = seg.t
                        estado = "tocando"
                        qualidade = repV.rotulo
                    } catch {
                        anota("video \(seg.t) falhou: \((error as NSError).localizedDescription)")
                    }

                    if let repA = repAudio, let ia = initAudio, i < aSegs.count {
                        let asg = aSegs[i]
                        do {
                            let claroA = try await baixaEDecifra(m, repA, asg.t, ia, key)
                            fonte.publicarAudio(.init(numero: asg.t, duracao: asg.d, dados: claroA))
                            ultimoAudio = asg.t
                        } catch {
                            anota("audio \(asg.t) falhou: \((error as NSError).localizedDescription)")
                        }
                    }
                    montaPlayerSePuder()
                }

                atualizaAtraso()
                let espera = max(1.0, m.duracaoSegmento)
                try await Task.sleep(nanoseconds: UInt64(espera * 1_000_000_000))
            }
        } catch {
            if !Task.isCancelled {
                erro = (error as NSError).localizedDescription
                estado = "erro"
            }
        }
    }

    private func preparaInicializacoes(_ m: MPD) async throws {
        guard let repV = repVideo else {
            throw NSError(domain: "motor", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "manifesto sem faixa de video"])
        }
        guard let uV = m.urlInicializacao(repV) else {
            throw NSError(domain: "motor", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "manifesto sem initialization do video"])
        }
        let dV = try await baixa(uV)
        var dA: Data?
        if let repA = repAudio, let uA = m.urlInicializacao(repA) {
            dA = try? await baixa(uA)
        }
        initVideo = dV
        initAudio = dA
        fonte.definirInicializacao(video: dV, larguraVideo: repV.bandwidth,
                                   audio: dA, larguraAudio: repAudio?.bandwidth ?? 0)
        anota("init ok: video \(dV.count) B, audio \(dA?.count ?? 0) B")
    }

    /// Cria o item do AVPlayer so quando a playlist ja tem conteudo.
    private func montaPlayerSePuder() {
        // a playlist de audio so pode estar vazia se o canal nao tiver audio
        let audioPronto = (repAudio == nil) || ultimoAudio > 0
        guard !itemCriado, ultimoVideo > 0, audioPronto else { return }
        itemCriado = true
        let asset = fonte.asset()
        urlLocal = asset.url
        anota("montando o player")
        let item = AVPlayerItem(asset: asset)
        // se o AVPlayer recusar a montagem, o motivo aparece na tela
        item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] st in
                guard let self = self, st == .failed else { return }
                self.erro = item.error?.localizedDescription ?? "o player recusou a montagem"
                self.estado = "erro"
            }
            .store(in: &observers)
        NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] nota in
                let e = nota.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                self?.erro = e?.localizedDescription ?? "a reproducao falhou"
                self?.estado = "erro"
            }
            .store(in: &observers)
        player.replaceCurrentItem(with: item)
        player.play()
    }

    private func baixaEDecifra(_ m: MPD, _ rep: MPD.Representacao, _ t: Int,
                               _ initSeg: Data, _ key: Data) async throws -> Data {
        guard let u = m.urlFragmento(rep, t: t) else {
            throw NSError(domain: "motor", code: 6,
                          userInfo: [NSLocalizedDescriptionKey: "sem url de fragmento para \(t)"])
        }
        let cifrado = try await baixa(u)
        return try CENC.decifra(initSegment: initSeg, segmento: cifrado, chave: key)
    }

    // MARK: - utilidades

    private func relativo(_ caminho: String) -> URL {
        let limpo = caminho.hasPrefix("/") ? String(caminho.dropFirst()) : caminho
        return base.appendingPathComponent(limpo)
    }

    private func pegaChave(_ url: URL) async throws -> Data {
        let dados = try await baixa(url)
        let lic = try JSONDecoder().decode(ChaveClearKey.self, from: dados)
        guard let k = lic.keys.first?.k else {
            throw NSError(domain: "motor", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "licenca sem chave"])
        }
        guard let d = Data(base64Url: k), d.count == 16 else {
            throw NSError(domain: "motor", code: 5,
                          userInfo: [NSLocalizedDescriptionKey: "chave invalida"])
        }
        return d
    }

    private func baixa(_ url: URL) async throws -> Data {
        var pedido = URLRequest(url: url)
        pedido.timeoutInterval = 20
        pedido.setValue(MotorPlayer.ua, forHTTPHeaderField: "User-Agent")
        pedido.setValue("https://www.vivotv.com.br", forHTTPHeaderField: "Origin")
        pedido.setValue("https://www.vivotv.com.br/", forHTTPHeaderField: "Referer")
        let (d, r) = try await URLSession.shared.data(for: pedido)
        if let h = r as? HTTPURLResponse, h.statusCode >= 400 {
            let consulta = url.query.map { "?" + $0 } ?? ""
            throw NSError(domain: "motor", code: h.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "HTTP \(h.statusCode) em \(url.path)\(consulta)"])
        }
        return d
    }

    private func getJSON<T: Decodable>(_ url: URL) async throws -> T {
        let d = try await baixa(url)
        return try JSONDecoder().decode(T.self, from: d)
    }

    private func atualizaAtraso() {
        guard let m = mpd, let ultimo = m.ultimoTempo else { return }
        let atual = ultimoVideo > 0 ? ultimoVideo : ultimo
        let segundos = Double(ultimo - atual) / 10_000_000
        atrasoSegundos = segundos > 0 ? Int(segundos) : 0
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
