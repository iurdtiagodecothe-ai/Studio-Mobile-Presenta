# Apresenta Estúdio — como instalar pelo Windows (sem Mac)

Mesmo processo do Apresenta: o GitHub compila o app num Mac virtual e gera o `Estudio.ipa`; o Sideloadly instala no iPad/iPhone.

## Parte 1 — Compilar no GitHub
1. Descompacte este zip no Windows.
2. github.com → **New repository** → nome `estudio` → **Public** → **Create repository**.
3. **uploading an existing file** → arraste TODO o conteúdo (pastas `.github` e `Estudio`, e o arquivo `project.yml`). Confira que `.github` apareceu. **Commit changes**.
4. Aba **Actions** → **Build IPA** → **Run workflow**. Espere ficar verde.
5. Baixe **Estudio-ipa** em *Artifacts* (zip: descompacte para obter `Estudio.ipa`).

Se ficar vermelho: abra o passo **Compilar** e me mande as últimas linhas do texto.

## Parte 2 — Instalar com Sideloadly
Igual ao Apresenta: arraste `Estudio.ipa`, Apple ID, **Start**; depois Modo Desenvolvedor e Confiar no perfil. Com Apple ID grátis expira em 7 dias.

## Novidades da v1.6
- **Legendas com estilos**: Caixa, Contorno, Sombra, Faixa e Destaque; tamanho pequeno/médio/grande; animação (surgir ou pulo).
- **Música que abaixa sozinha**: a música desce de volume quando há voz (nos vídeos e nos áudios). Dá para desligar por música.
- **Limpeza de ruído** (Leve/Média/Forte) nas gravações, músicas e no som dos clipes de vídeo: corta graves de vento e ar e o chiado nas pausas.

## Áudio sozinho
Na biblioteca, toque em + e escolha **Novo áudio**: gravar voz ou importar, forma de onda, dividir no ponto atual, cortar início e fim, volume, entrada e saída suaves, normalizar, reordenar, e exportar em M4A.

## Versão 1: montar vídeo curto (9:16)
- **Clipes**: fotos e vídeos da galeria, ou gravar com a câmera própria do app (lentes, zoom, exposição, foco, lanterna, grade, HD/4K, 24/30/60 fps, modos e predefinições salvas). Cortar início/fim, duração das fotos, silenciar, legenda (topo/centro/baixo), reordenar, excluir.
- **Looks de cor** por clipe (Vívido, Quente, Frio, Cinema, P&B, Vintage, Suave, Dramático) com ajustes finos; o look é gravado no clipe na primeira vez (pode demorar um pouco).
- **Transições** (a partir do 2º clipe): dissolver, fade pelo preto, deslizar, subir e zoom.
- **Áudio**: música de fundo (arquivo) e gravação de voz, com volume e ponto de início.
- **Exportar**: MP4 1080×1920 com legendas; compartilhar ou salvar nas Fotos.
