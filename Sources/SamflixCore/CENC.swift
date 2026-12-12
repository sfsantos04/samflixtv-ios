import Foundation

/// Decifrador CENC / ClearKey.
///
/// A Apple nao expoe EME para ClearKey, entao o segmento e decifrado aqui
/// e entregue em claro ao AVPlayer por um servidor local de loopback.
public enum CENCError: Error {
    case caixaAusente(String)
    case crypto(Int32)
}

struct Caixa {
    let tipo: String
    let inicio: Int      // inicio do payload
    let fim: Int         // fim da caixa
}

enum MP4 {
    static func caixas(_ d: [UInt8], _ ini: Int = 0, _ fim: Int = -1) -> [Caixa] {
        let limite = fim < 0 ? d.count : fim
        var off = ini
        var saida: [Caixa] = []
        while off + 8 <= limite {
            var tam = Int(u32(d, off))
            let tipo = String(bytes: d[(off + 4)..<(off + 8)], encoding: .ascii) ?? "????"
            var cab = 8
            if tam == 1 {
                if off + 16 > limite { break }
                tam = Int(u64(d, off + 8)); cab = 16
            } else if tam == 0 {
                tam = limite - off
            }
            if tam < cab || off + tam > limite { break }
            saida.append(Caixa(tipo: tipo, inicio: off + cab, fim: off + tam))
            off += tam
        }
        return saida
    }

    static func acha(_ d: [UInt8], _ caminho: [String], _ ini: Int = 0, _ fim: Int = -1) -> Caixa? {
        guard let alvo = caminho.first else { return nil }
        for c in caixas(d, ini, fim) where c.tipo == alvo {
            if caminho.count == 1 { return c }
            if let achado = acha(d, Array(caminho.dropFirst()), c.inicio, c.fim) { return achado }
        }
        return nil
    }

    static func u32(_ d: [UInt8], _ o: Int) -> UInt32 {
        guard o + 4 <= d.count else { return 0 }
        return (UInt32(d[o]) << 24) | (UInt32(d[o + 1]) << 16) | (UInt32(d[o + 2]) << 8) | UInt32(d[o + 3])
    }
    static func i32(_ d: [UInt8], _ o: Int) -> Int32 { Int32(bitPattern: u32(d, o)) }
    static func u16(_ d: [UInt8], _ o: Int) -> UInt16 {
        guard o + 2 <= d.count else { return 0 }
        return (UInt16(d[o]) << 8) | UInt16(d[o + 1])
    }
    static func u64(_ d: [UInt8], _ o: Int) -> UInt64 {
        guard o + 8 <= d.count else { return 0 }
        var v: UInt64 = 0
        for i in 0..<8 { v = (v << 8) | UInt64(d[o + i]) }
        return v
    }
}

public struct InfoCifra {
    public let kid: Data
    public let ivPorAmostra: Int
    public let temPadrao: Bool
}

public struct Amostra {
    public let offset: Int
    public let tamanho: Int
    public let iv: [UInt8]
    public let subamostras: [(claro: Int, protegido: Int)]
}

public enum CENC {

    /// Le a caixa tenc do segmento de inicializacao (scheme cenc ou cbcs).
    public static func infoCifra(initSegment: Data) throws -> InfoCifra {
        let d = [UInt8](initSegment)
        guard let stsd = MP4.acha(d, ["moov", "trak", "mdia", "minf", "stbl", "stsd"]) else {
            throw CENCError.caixaAusente("stsd")
        }
        for entrada in MP4.caixas(d, stsd.inicio + 8, stsd.fim)
        where entrada.tipo == "encv" || entrada.tipo == "enca" {
            let base = entrada.inicio + (entrada.tipo == "encv" ? 78 : 28)
            guard let sinf = MP4.acha(d, ["sinf"], base, entrada.fim) else { continue }
            for c in MP4.caixas(d, sinf.inicio, sinf.fim) where c.tipo == "schi" {
                for t in MP4.caixas(d, c.inicio, c.fim) where t.tipo == "tenc" {
                    let ver = d[t.inicio]
                    if ver == 0 {
                        guard t.inicio + 24 <= d.count else { throw CENCError.caixaAusente("tenc curto") }
                        return InfoCifra(kid: Data(d[(t.inicio + 8)..<(t.inicio + 24)]),
                                         ivPorAmostra: Int(d[t.inicio + 7]),
                                         temPadrao: d[t.inicio + 5] != 0)
                    }
                    guard t.inicio + 23 <= d.count else { throw CENCError.caixaAusente("tenc curto") }
                    return InfoCifra(kid: Data(d[(t.inicio + 7)..<(t.inicio + 23)]),
                                     ivPorAmostra: Int(d[t.inicio + 6]),
                                     temPadrao: d[t.inicio + 5] != 0)
                }
            }
        }
        throw CENCError.caixaAusente("tenc")
    }

    /// Amostras do segmento: offset, tamanho, IV e subamostras (cenc com pattern).
    public static func amostras(_ seg: [UInt8], ivSize: Int = 16) -> [Amostra] {
        let nIv = max(8, min(16, ivSize))
        guard let moof = MP4.acha(seg, ["moof"]) else { return [] }
        var saida: [Amostra] = []
        for traf in MP4.caixas(seg, moof.inicio, moof.fim) where traf.tipo == "traf" {
            var tamanhos: [Int] = []
            var ivs: [[UInt8]] = []
            var subs: [[(Int, Int)]] = []
            var dataOff = 0
            var baseDados = moof.inicio - 8
            for c in MP4.caixas(seg, traf.inicio, traf.fim) {
                switch c.tipo {
                case "tfhd":
                    let flags = MP4.u32(seg, c.inicio) & 0xFFFFFF
                    var p = c.inicio + 4
                    if flags & 0x01 != 0 { baseDados = Int(MP4.u64(seg, p)); p += 8 }
                    if flags & 0x02 != 0 { p += 4 }
                    if flags & 0x08 != 0 { p += 4 }
                    if flags & 0x10 != 0 { p += 4 }
                    if flags & 0x20 != 0 { p += 4 }
                case "trun":
                    let flags = MP4.u32(seg, c.inicio) & 0xFFFFFF
                    let n = Int(MP4.u32(seg, c.inicio + 4))
                    var p = c.inicio + 8
                    if flags & 0x01 != 0 { dataOff = Int(MP4.i32(seg, p)); p += 4 }
                    if flags & 0x04 != 0 { p += 4 }
                    for _ in 0..<n {
                        if flags & 0x100 != 0 { p += 4 }
                        if flags & 0x200 != 0 { tamanhos.append(Int(MP4.u32(seg, p))); p += 4 }
                        else if flags & 0x400 != 0 { p += 4 }
                        if flags & 0x800 != 0 { p += 4 }
                    }
                case "senc":
                    let flags = MP4.u32(seg, c.inicio) & 0xFFFFFF
                    let n = Int(MP4.u32(seg, c.inicio + 4))
                    var p = c.inicio + 8
                    for _ in 0..<n {
                        guard p + nIv <= seg.count else { break }
                        ivs.append(Array(seg[p..<(p + nIv)])); p += nIv
                        if flags & 0x02 != 0 {
                            guard p + 2 <= seg.count else { break }
                            let q = Int(MP4.u16(seg, p)); p += 2
                            var lista: [(Int, Int)] = []
                            for _ in 0..<q {
                                guard p + 6 <= seg.count else { break }
                                let claro = Int(MP4.u16(seg, p))
                                let prot = Int(MP4.u32(seg, p + 2))
                                p += 6
                                lista.append((claro, prot))
                            }
                            subs.append(lista)
                        } else {
                            subs.append([])
                        }
                    }
                default: break
                }
            }
            var off = baseDados + dataOff
            for (k, tam) in tamanhos.enumerated() {
                let iv = k < ivs.count ? ivs[k] : []
                let sa = k < subs.count ? subs[k] : []
                saida.append(Amostra(offset: off, tamanho: tam, iv: iv,
                                     subamostras: sa.map { (claro: $0.0, protegido: $0.1) }))
                off += tam
            }
        }
        return saida
    }

    /// Fluxo de chave (keystream) do AES-CTR para uma amostra inteira.
    static func fluxo(_ chave: [UInt8], _ iv: [UInt8], tamanho: Int) -> [UInt8] {
        var k = chave
        if k.count != 16 { k = Array(k.prefix(16)) + [UInt8](repeating: 0, count: max(0, 16 - k.count)) }
        return AES128.ctr(Array(k.prefix(16)), iv: iv, dados: [UInt8](repeating: 0, count: max(0, tamanho)))
    }

    /// Decifra um segmento inteiro; devolve bytes em claro do mesmo tamanho.
    ///
    /// O contador de cada amostra corre por TODOS os bytes dela, inclusive os
    /// trechos em claro das subamostras — por isso o fluxo e gerado do tamanho
    /// da amostra e aplicado so nas faixas protegidas.
    public static func decifra(initSegment: Data, segmento: Data, chave: Data) throws -> Data {
        let info = try infoCifra(initSegment: initSegment)
        let seg = [UInt8](segmento)
        var out = seg
        let key = [UInt8](chave)
        let nIv = info.ivPorAmostra == 0 ? 16 : info.ivPorAmostra

        for a in amostras(seg, ivSize: nIv) where !a.iv.isEmpty {
            guard a.offset >= 0, a.offset + a.tamanho <= seg.count, a.tamanho > 0 else { continue }
            let ks = fluxo(key, a.iv, tamanho: a.tamanho)
            if a.subamostras.isEmpty {
                for i in 0..<a.tamanho { out[a.offset + i] ^= ks[i] }
            } else {
                var p = 0
                for sa in a.subamostras {
                    p += sa.claro
                    guard sa.protegido > 0 else { continue }
                    guard p + sa.protegido <= a.tamanho else { break }
                    for i in 0..<sa.protegido { out[a.offset + p + i] ^= ks[p + i] }
                    p += sa.protegido
                }
            }
        }
        return Data(out)
    }
}
