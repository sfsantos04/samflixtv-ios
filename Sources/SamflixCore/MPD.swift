import Foundation

/// Manifesto DASH do CDN, no subconjunto que a operadora entrega:
/// SegmentTemplate com $Time$, janela dinamica e uma Representacao por qualidade.
///
/// A leitura e feita por varredura de tags, sem XMLDocument: ele nao existe no
/// build iOS e no Linux muda de modulo. Um leitor proprio resolve nos dois e
/// aceita o manifesto com namespace padrao sem reclamar.
public struct MPD {

    public struct Representacao: Equatable {
        public let id: String
        public let bandwidth: Int
        public let largura: Int?
        public let altura: Int?
        public let tipo: String          // video | audio | text
        public var rotulo: String { altura.map { "\($0)p" } ?? (tipo == "audio" ? "audio" : id) }
    }

    public struct Segmento {
        public let t: Int
        public let d: Double
    }

    public let tipo: String
    public let duracao: Double?
    public let janelaAtras: Double?
    public let atualizaCada: Double
    public let baseURL: URL?
    public let template: String?
    public let timescale: Int
    public let representacoes: [Representacao]
    public let segmentos: [Segmento]

    // MARK: - leitura

    /// Uma tag do documento: nome e atributos.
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
            // nome: volta ate o espaco anterior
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

        func primeiro(_ nome: String) -> Tag? { lista.first { $0.nome == nome } }

        let mpdTag = primeiro("MPD")
        let tipo = mpdTag?.atributos["type"] ?? "dynamic"

        var reps: [Representacao] = []
        var tipoAtual = "video"
        for t in lista {
            if t.nome == "AdaptationSet" {
                let ct = t.atributos["contentType"] ?? ""
                if !ct.isEmpty { tipoAtual = ct }
                else if let mime = t.atributos["mimeType"] {
                    tipoAtual = mime.contains("audio") ? "audio" : (mime.contains("text") ? "text" : "video")
                }
            }
            if t.nome == "Representation" {
                reps.append(Representacao(id: t.atributos["id"] ?? "",
                                          bandwidth: Int(t.atributos["bandwidth"] ?? "0") ?? 0,
                                          largura: Int(t.atributos["width"] ?? ""),
                                          altura: Int(t.atributos["height"] ?? ""),
                                          tipo: tipoAtual))
            }
        }

        var segs: [Segmento] = []
        let tmpl = primeiro("SegmentTemplate")
        let escala = Int(tmpl?.atributos["timescale"] ?? "10000000") ?? 10_000_000
        for t in lista where t.nome == "S" {
            let inicio = Int(t.atributos["t"] ?? "0") ?? 0
            let dur = Double(t.atributos["d"] ?? "0") ?? 0
            segs.append(Segmento(t: inicio, d: dur / Double(escala)))
        }

        let base = valor(texto, "BaseURL")

        return MPD(tipo: tipo,
                   duracao: duracaoIso(mpdTag?.atributos["mediaPresentationDuration"]),
                   janelaAtras: duracaoIso(mpdTag?.atributos["timeShiftBufferDepth"]),
                   atualizaCada: duracaoIso(mpdTag?.atributos["minimumUpdatePeriod"]) ?? 3,
                   baseURL: base.flatMap { URL(string: $0) },
                   template: tmpl?.atributos["media"],
                   timescale: escala,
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

    public func urlFragmento(_ rep: Representacao, t: Int) -> URL? {
        guard let base = baseURL, let tmpl = template else { return nil }
        let caminho = tmpl
            .replacingOccurrences(of: "$RepresentationID$", with: rep.id)
            .replacingOccurrences(of: "$Bandwidth$", with: String(rep.bandwidth))
            .replacingOccurrences(of: "$Time$", with: String(t))
        if let u = URL(string: caminho, relativeTo: base) { return u.absoluteURL }
        return URL(string: base.absoluteString + caminho)
    }

    public var videos: [Representacao] { representacoes.filter { $0.tipo == "video" } }
    public var audios: [Representacao] { representacoes.filter { $0.tipo == "audio" } }

    public var melhorVideo: Representacao? {
        var melhor: Representacao?
        for r in videos where r.tipo == "video" {
            if melhor == nil { melhor = r; continue }
            let altR = r.altura ?? 0, altM = melhor!.altura ?? 0
            if altR > altM || (altR == altM && r.bandwidth > melhor!.bandwidth) { melhor = r }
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
