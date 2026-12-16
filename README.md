# autoQuantize

Ação do Reaper que coloca a guitarra ou o baixo no tempo de uma música original. A faixa original não é editada: ela só serve de referência. O instrumento pode ser esticado (o take continua inteiro) ou cortado nos ataques.

Não é um VST. Um efeito em tempo real não reescreve os itens na timeline. O autoQuantize abre uma janela dentro do Reaper e grava a correção num único passo de desfazer.

## Requisitos

- REAPER 6 ou mais novo (o Lua já vem dentro do Reaper; não instale outro)
- [ReaPack](https://reapack.com/)
- Extensão ReaImGui (repositório ReaTeam Extensions)

## Instalação

1. No Reaper, instale o ReaPack se ele ainda não estiver nas extensões: Extensions > ReaPack > Browse packages.
2. No ReaPack, procure **ReaImGui** no repositório ReaTeam Extensions e instale.
3. Abra Actions > Show action list.
4. Em ReaScript, use **Load** e escolha `src/autoQuantize.lua`. Os outros arquivos `.lua` precisam continuar na mesma pasta.
5. Rode a ação **autoQuantize**. Se quiser, clique com o botão direito na ação e marque **Show in toolbar** para deixá-la num botão.

A janela pode ser encaixada num docker do Reaper, arrastando a barra de título.

## Uso num cover

1. Coloque a música original e a gravação do instrumento em itens de áudio. Itens MIDI são ignorados.
2. Selecione só o item da música original e clique em **Definir referência**.
3. Selecione o item da guitarra ou do baixo e clique em **Definir instrumento**.
4. Escolha o perfil (Guitarra ou Baixo) e o modo:
   - **Esticar** puxa o take com stretch markers e preserva o tom.
   - **Cortar** divide um pouco antes de cada ataque, move o pedaço e aplica um crossfade de 8 ms. Os pedaços não são colados.
5. A grade padrão é colcheia (1/8). Força 100% cola no tempo. A janela de 25% deixa quieta uma nota que já está longe — uma síncopa não é puxada para o tempo vizinho.
6. Clique em **Analisar**. A janela mostra o BPM, a quantidade de tempos, os ataques e quantos serão movidos.
7. Se o BPM detectado estiver errado, ajuste **BPM manual** (0 volta para o automático). Isso recalcula a grade sem ler o áudio de novo.
8. Clique em **Aplicar**. Ctrl+Z desfaz a correção inteira.

A opção **Todos os itens da faixa do instrumento que cruzam a referência** corrige cada take de áudio dessa faixa que estiver por cima da música original. A referência, mesmo que esteja na mesma faixa, não é modificada.

Fora do trecho em que os dois itens se sobrepõem, o instrumento não é quantizado.

## Teste da matemática, dentro do Reaper

Não é preciso instalar Lua no Windows. Em Actions > Show action list > ReaScript > Load, escolha `src/test_quantize.lua`.

O script confere nota atrasada, força pela metade, nota fora da janela, dois ataques no mesmo ponto, limite de esticamento de 1,5×, detecção de BPM e a diferença entre guitarra e baixo. Uma caixa de mensagem diz se passou. O projeto aberto não é editado.

## Teste manual no Reaper

1. Importe uma música com andamento estável e um take de guitarra ou baixo gravado por cima, com alguns ataques atrasados ou adiantados.
2. Defina a música como referência e o instrumento como alvo. Analise.
3. Confira se o BPM mostrado está perto do tempo da música. Se vier o dobro ou a metade e o projeto já estiver no BPM certo, o script deve preferir o BPM do projeto. Se não estiver, corrija no campo manual antes de aplicar.
4. Aplique no modo **Esticar**.
5. Ouça a referência e o instrumento juntos. A referência precisa continuar no mesmo lugar. O instrumento deve aproximar os ataques da grade sem mudar o tom.
6. Desfaça com Ctrl+Z. A referência e o instrumento voltam ao estado anterior.
7. Analise de novo e aplique no modo **Cortar**. Cada ataque movido vira um pedaço com um fade curto, e os pedaços continuam separados para ajuste manual.

## Limites

- O tempo é o pulso da mix original, não uma comparação das duas formas de onda. Guitarra e baixo não atacam junto com cada batida da bateria.
- Um andamento que muda muito no meio da música pode pedir o BPM manual, ou um resultado só aproximado.
- Nenhum trecho é comprimido ou expandido além de 1,5× em relação à velocidade atual do take. Ataques que exigiriam mais do que isso são segurados, e a janela avisa.
- Item invertido e item MIDI não entram na análise.
- O algoritmo de stretch é o do projeto, com **preserve pitch** ligado no take.
