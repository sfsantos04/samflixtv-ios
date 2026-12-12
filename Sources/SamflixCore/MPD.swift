import Foundation

/// Manifesto DASH do CDN, no subconjunto que a operadora entrega.
///
/// Cada AdaptationSet tem o seu SegmentTemplate (video e audio sao faixas
/// separadas, com timescale proprio e fragmentos proprios), entao a leitura
/// guarda o template dentro de cada Representacao. Ler so o primeiro template
/// daria video sem audio.
public struct MPD {

    public struct Representacao: Equatable {
        public let id: String
        public let bandwidth: Int
        public let largura: Int?
        public let altura: Int?
        public let tipo: String            // video | audio | text
        public let media: String
        public let inicializacao: String?
        public let timescale: Int
        public let timeline: [Segmento]

        public var rotulo: String { altura.map { "\($0)p" } ?? (tipo == "audio" ? "audio" : id) }

        public static func == (a: Representacao, b: Representacao) -> Bool {
            a.id == b.id && a.bandwidth == b.bandwidth && a.tipo == b.tipo
        }
    }

    public struct Segmento: Equatable {
        public let t: Int
        public let d: Double
    }

    public let tipo: String
    public let duracao: Double?
    public let janelaAtras: Double?
    public let atualizaCada: Double
    public let baseURL: URL?
    public let representacoes: [Representacao]
    public let segmentos: [Segmento]

    // MARK: - varredura de tags (sem XMLDocument: nao existe no iOS)

    struct Tag {
        let nome: String
        let atributos: [String: String]
    }

    static func tags(_ texto: String) -> [Tag] {
        var saida: [Tag] = []
        var i = texto.startIndex
        while let abre = texto[i...].firstIndex(of: "<") {
            guard let fecha = texto[abre...].firstIndex(of: ">") else { break }
            var corpo = String(texto[texto.index(after: abre)..<fecha])
            if corpo.hasPrefix("/") { i = texto.index(after: fecha); continue }
            if corpo.hasSuffix("/") { corpo.removeLast() }
            let nome = corpo.prefix { !$0.isWhitespace && $0 != "/" }
            if !nome.isEmpty, nome.first != "?", nome.first != "!" {
                saida.append(Tag(nome: String(nome), atributos: atributos(corpo)))
            }
            i = texto.index(after: fecha)
        }
        return saida
    }

    static func atributos(_ corpo: String) -> [String: String] {
        var d: [String: String] = [:]
        var i = corpo.startIndex
        while let igual = corpo[i...].firstIndex(of: "=") {
            var j = igual
            while j > corpo.startIndex {
                let anterior = corpo.index(before: j)
                if corpo[anterior].isWhitespace { break }
                j = anterior
            }
            let nome = String(corpo[j..<igual]).trimmingCharacters(in: .whitespaces)
            var k = corpo.index(after: igual)
            guard k < corpo.endIndex else { break }
            let aspas = corpo[k]
            if aspas == "\"" || aspas == "'" {
                k = corpo.index(after: k)
                if let fim = corpo[k...].firstIndex(of: aspas) {
                    d[nome] = String(corpo[k..<fim])
                    i = corpo.index(after: fim)
                    continue
                }
            }
            i = corpo.index(after: igual)
        }
        return d
    }

    static func valor(_ texto: String, _ tag: String) -> String? {
        guard let abre = texto.range(of: "<\(tag)") else { return nil }
        guard let fecha = texto[abre.upperBound...].range(of: ">") else { return nil }
        let inicioConteudo = fecha.upperBound
        guard let fim = texto[inicioConteudo...].range(of: "</\(tag)>") else { return nil }
        return String(texto[inicioConteudo..<fim.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func parse(_ dados: Data) throws -> MPD {
        let texto = String(decoding: dados, as: UTF8.self)
        let lista = tags(texto)
        let mpdTag = lista.first { $0.nome == "MPD" }
        let tipo = mpdTag?.atributos["type"] ?? "dynamic"

        var reps: [Representacao] = []
        var tipoAtual = "video"
        var mediaAtual = ""
        var initAtual: String?
        var escalaAtual = 10_000_000
        var timelineAtual: [Segmento] = []
        var proximoT = 0

        // varredura com estado: cada AdaptationSet tem template e timeline proprios
        for t in lista {
            switch t.nome {
            case "AdaptationSet":
                let ct = t.atributos["contentType"] ?? ""
                if !ct.isEmpty { tipoAtual = ct }
                else if let mime = t.atributos["mimeType"] {
                    tipoAtual = mime.contains("audio") ? "audio" : (mime.contains("text") ? "text" : "video")
                }
                mediaAtual = ""
                initAtual = nil
                escalaAtual = 10_000_000
                timelineAtual = []
                proximoT = 0
            case "SegmentTemplate":
                mediaAtual = t.atributos["media"] ?? ""
                initAtual = t.atributos["initialization"]
                escalaAtual = Int(t.atributos["timescale"] ?? "10000000") ?? 10_000_000
            case "S":
                // r = repeticao: o CDN declara um <S> com r="19" e isso vale por
                // 20 segmentos. Ignorar o r deixava a timeline com 1 item so.
                // t ausente = continua do segmento anterior (o CDN usa isso no audio)
                let dur = Double(t.atributos["d"] ?? "0") ?? 0
                let repet = min(Int(t.atributos["r"] ?? "0") ?? 0, 300)
                var quando = t.atributos["t"].flatMap { Int($0) } ?? proximoT
                for _ in 0...max(0, repet) {
                    timelineAtual.append(Segmento(t: quando, d: dur / Double(escalaAtual)))
                    quando += Int(dur)
                }
                proximoT = quando
            case "Representation":
                reps.append(Representacao(id: t.atributos["id"] ?? "",
                                          bandwidth: Int(t.atributos["bandwidth"] ?? "0") ?? 0,
                                          largura: Int(t.atributos["width"] ?? ""),
                                          altura: Int(t.atributos["height"] ?? ""),
                                          tipo: tipoAtual,
                                          media: mediaAtual,
                                          inicializacao: initAtual,
                                          timescale: escalaAtual,
                                          timeline: timelineAtual))
            default: break
            }
        }

        // a timeline de referencia e a do video (borda do ao vivo, atraso)
        var segs: [Segmento] = []
        for r in reps where r.tipo == "video" { segs = r.timeline; break }

        return MPD(tipo: tipo,
                   duracao: duracaoIso(mpdTag?.atributos["mediaPresentationDuration"]),
                   janelaAtras: duracaoIso(mpdTag?.atributos["timeShiftBufferDepth"]),
                   atualizaCada: duracaoIso(mpdTag?.atributos["minimumUpdatePeriod"]) ?? 3,
                   baseURL: valor(texto, "BaseURL").flatMap { URL(string: $0) },
                   representacoes: reps,
                   segmentos: segs)
    }

    /// "PT2M0.120S" -> 120.12
    public static func duracaoIso(_ s: String?) -> Double? {
        guard let s = s, s.hasPrefix("PT") else { return nil }
        var total = 0.0
        var num = ""
        for c in s.dropFirst(2) {
            if c.isNumber || c == "." { num.append(c); continue }
            guard let v = Double(num) else { num = ""; continue }
            switch c {
            case "H": total += v * 3600
            case "M": total += v * 60
            case "S": total += v
            default: break
            }
            num = ""
        }
        return total
    }

    private func monta(_ template: String, _ rep: Representacao, t: String) -> URL? {
        guard let base = baseURL else { return nil }
        let caminho = template
            .replacingOccurrences(of: "$RepresentationID$", with: rep.id)
            .replacingOccurrences(of: "$Bandwidth$", with: String(rep.bandwidth))
            .replacingOccurrences(of: "$Time$", with: t)
        if let u = URL(string: caminho, relativeTo: base) { return u.absoluteURL }
        return URL(string: base.absoluteString + caminho)
    }

    public func urlFragmento(_ rep: Representacao, t: Int) -> URL? {
        monta(rep.media, rep, t: String(t))
    }

    /// O init vem do atributo initialization do SegmentTemplate, nao do media.
    public func urlInicializacao(_ rep: Representacao) -> URL? {
        guard let ini = rep.inicializacao else { return nil }
        return monta(ini, rep, t: "Init")
    }

    public var videos: [Representacao] { representacoes.filter { $0.tipo == "video" } }
    public var audios: [Representacao] { representacoes.filter { $0.tipo == "audio" } }

    public var melhorVideo: Representacao? {
        var melhor: Representacao?
        for r in videos {
            guard let m = melhor else { melhor = r; continue }
            let altR = r.altura ?? 0, altM = m.altura ?? 0
            if altR > altM || (altR == altM && r.bandwidth > m.bandwidth) { melhor = r }
        }
        return melhor
    }

    /// Audio de maior banda (normalmente uma faixa so).
    public var melhorAudio: Representacao? {
        var melhor: Representacao?
        for a in audios {
            guard let m = melhor else { melhor = a; continue }
            if a.bandwidth > m.bandwidth { melhor = a }
        }
        return melhor
    }

    public var ultimoTempo: Int? { segmentos.last?.t }

    public var duracaoSegmento: Double {
        guard !segmentos.isEmpty else { return 6 }
        var soma = 0.0
        for s in segmentos { soma += s.d }
        return soma / Double(segmentos.count)
    }
}
