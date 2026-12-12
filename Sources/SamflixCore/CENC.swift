import Foundation
import CommonCrypto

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
                        return InfoCifra(kid: Data(d[(t.inicio + 8)..<(t.inicio + 24)]),
                                         ivPorAmostra: Int(d[t.inicio + 7]),
                                         temPadrao: d[t.inicio + 5] != 0)
                    }
                    return InfoCifra(kid: Data(d[(t.inicio + 7)..<(t.inicio + 23)]),
                                     ivPorAmostra: Int(d[t.inicio + 6]),
                                     temPadrao: d[t.inicio + 5] != 0)
                }
            }
        }
        throw CENCError.caixaAusente("tenc")
    }

    /// Amostras do segmento: offset, tamanho, IV e subamostras (cenc com pattern).
    public static func amostras(_ seg: [UInt8]) -> [Amostra] {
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
                        ivs.append(Array(seg[p..<(p + 16)])); p += 16
                        if flags & 0x02 != 0 {
                            let q = Int(MP4.u16(seg, p)); p += 2
                            var lista: [(Int, Int)] = []
                            for _ in 0..<q {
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

    /// AES-128-CTR, IV da amostra completado com zeros ate 16 bytes.
    static func ctr(_ chave: [UInt8], _ iv: [UInt8]) throws -> CCCryptorRef {
        var iv16 = iv
        if iv16.count < 16 { iv16.append(contentsOf: [UInt8](repeating: 0, count: 16 - iv16.count)) }
        var ref: CCCryptorRef?
        let st = iv16.withUnsafeBufferPointer { ivp in
            chave.withUnsafeBufferPointer { kp in
                CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR),
                                        CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                                        ivp.baseAddress, kp.baseAddress, kCCKeySizeAES128,
                                        nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &ref)
            }
        }
        guard st == kCCSuccess, let r = ref else { throw CENCError.crypto(st) }
        return r
    }

    static func aplicar(_ ref: CCCryptorRef, _ bloco: ArraySlice<UInt8>) -> [UInt8] {
        let src = Array(bloco)
        var saida = [UInt8](repeating: 0, count: src.count)
        var movido = 0
        _ = src.withUnsafeBytes { s in
            saida.withUnsafeMutableBytes { dst in
                CCCryptorUpdate(ref, s.baseAddress, src.count, dst.baseAddress, src.count, &movido)
            }
        }
        return saida
    }

    /// Decifra um segmento inteiro; devolve bytes em claro do mesmo tamanho.
    public static func decifra(initSegment: Data, segmento: Data, chave: Data) throws -> Data {
        _ = try infoCifra(initSegment: initSegment)
        let seg = [UInt8](segmento)
        var out = seg
        let key = [UInt8](chave)
        for a in amostras(seg) where !a.iv.isEmpty {
            guard a.offset >= 0, a.offset + a.tamanho <= seg.count else { continue }
            let ref = try ctr(key, a.iv)
            defer { CCCryptorRelease(ref) }
            if a.subamostras.isEmpty {
                out.replaceSubrange(a.offset..<(a.offset + a.tamanho),
                                    with: aplicar(ref, seg[a.offset..<(a.offset + a.tamanho)]))
            } else {
                var p = a.offset
                for sa in a.subamostras {
                    p += sa.claro
                    guard sa.protegido > 0, p + sa.protegido <= seg.count else { p += sa.protegido; continue }
                    out.replaceSubrange(p..<(p + sa.protegido),
                                        with: aplicar(ref, seg[p..<(p + sa.protegido)]))
                    p += sa.protegido
                }
            }
        }
        return Data(out)
    }
}
