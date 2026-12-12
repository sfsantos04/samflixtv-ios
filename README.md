# SamflixTV — iOS / tvOS

App nativo que toca os canais da operadora **no próprio aparelho**: o vídeo vem
direto do CDN, é decifrado localmente (CENC/ClearKey) e entra no AVPlayer por um
servidor de loopback. O bridge Samflix só entrega duas coisas: o manifesto e a
chave. Nada de vídeo passa por servidor.

## Por que assim

A Apple não expõe EME para ClearKey — só FairPlay. Sem EME, o AVPlayer não abre
um DASH cifrado. Então o caminho é o mesmo que qualquer player nativo de IPTV
usa: baixar o fragmento, decifrar com AES-128-CTR, e servir em claro ao AVPlayer
por `127.0.0.1`.

```
bridge /play  ──►  manifesto (aponta para o CDN) + chave (kid/k)
                        │
   CDN ──fragmento cifrado──► CENC.decifra ──► ServidorLocal (127.0.0.1)
                                                     │
                                              AVPlayer (HLS fMP4)
```

## Estrutura

```
Sources/SamflixCore/
  CENC.swift          leitura de caixas MP4 + AES-128-CTR por amostra/subamostra
  MPD.swift           manifesto DASH: SegmentTemplate $Time$, janela, qualidades
  ServidorLocal.swift servidor HTTP de loopback (Network.framework) que publica
                      um HLS de fragmentos já decifrados
  MotorPlayer.swift   orquestra: /play -> manifesto -> CDN -> decifra -> player
App/
  SamflixTVApp.swift  SwiftUI: grade de canais, player, estado
Tests/SamflixCoreTests/
  CoreTests.swift     MPD contra um recorte real do manifesto, e ida-e-volta do
                      CENC (cifra e decifra o mesmo buffer, compara byte a byte)
project.yml           projeto Xcode gerado por XcodeGen
.github/workflows/ios.yml   testes + build no macOS do GitHub, upload TestFlight
```

## Estado

- Núcleo escrito: CENC, MPD, servidor local, motor.
- Interface inicial: grade de canais e player com estado.
- **Nunca compilado**: esta máquina não tem Xcode. O primeiro build roda no CI
  (`.github/workflows/ios.yml`) ou num Mac.
- Falta trazer a interface rica da TV: OSD com barra e botões, Reppy/Ver do
  início, guia do dia, Info, áudio e legenda. A lógica já existe no app da TV e
  é portada tela a tela.

## Build

Num Mac com Xcode 15+:

```bash
brew install xcodegen
cd ios
xcodegen generate
open SamflixTV.xcodeproj
swift test          # testes do núcleo, sem simulador
```

No CI: faça push e o workflow roda os testes e o build. Para publicar no
TestFlight, cadastre os segredos `APP_STORE_KEY_ID`, `APP_STORE_ISSUER_ID`,
`APP_STORE_KEY` (chave .p8 em base64) e `APPLE_TEAM_ID`.

## Ajuste do servidor

O endereço do bridge fica em `Sessao.bridgeTexto` (padrão
`http://192.168.1.43:8803`). O iPhone precisa estar na mesma rede do container.

## Teste de fumaça (o que vale conferir primeiro)

1. `swift test` verde — prova MPD e CENC.
2. No app: abrir o 401 e ver `tocando · 1080p` no canto.
3. Se der erro, a mensagem mostra o passo: `HTTP 4xx em ...` é CDN ou token,
   `licenca sem chave` é o cofre, `sem segmento de inicializacao` é o manifesto.

## Diferença em relação à TV

A TV Samsung decifra com Shaka (EME ClearKey existe no Tizen). O iPhone não tem
EME, então o mesmo trabalho é feito à mão aqui. O resultado é idêntico: vídeo
decifrado no aparelho, CDN como origem.
