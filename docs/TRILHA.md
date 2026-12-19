# Trilha: uma conversa que mostra o raciocínio

Proposta de design para o chat do Mac Assistant. A trilha de plano, passos e subagentes já está no app (`TrailView.swift`, `TrailBuilder.swift`). O resto deste texto é a proposta original.

## O problema

No chat atual a conversa é uma lista que só cresce. Três coisas se perdem:

1. **A pergunta some.** Depois de alguns passos ela está fora da tela.
2. **O objetivo amplo se perde.** Não há relação visível entre o objetivo, as tarefas menores, as mudanças de plano e os pensamentos. Tudo é uma sequência plana de balões e linhas de ferramenta.
3. **O estado fica na memória do usuário.** Para saber o que já foi feito, ele rola e relê.

A literatura chama o terceiro ponto de *keyhole effect*: a informação é vista por uma fresta estreita. Um artigo recente de ciência cognitiva sobre chat em tarefas de vários passos mostra cinco mecanismos de degradação e propõe padrões híbridos (State Rail, Semantic Zoom, Ghost Layers, Mise en Place, Deictic Interaction) ([arXiv 2602.00947](https://arxiv.org/html/2602.00947v1)).

## O que a pesquisa mostrou

### Agentes e IA além do chat
- Uma conversa e uma delegação são coisas diferentes. A unidade de interação deixa de ser o turno e passa a ser a tarefa. O plano vira o objeto principal, e o resumo de reentrada importa mais que o fluxo quando o usuário não está olhando ([setproduct, 16 padrões](https://www.setproduct.com/blog/ai-agent-ui-design-patterns)).
- Esse mesmo guia descreve seis fases de uma tarefa delegada: intenção, plano, execução, ponto de decisão, resultado, auditoria. Ele afirma que a maioria dos produtos acerta a primeira e a terceira, e erra o resto.
- Padrões úteis dali: plano editável que continua na tela como registro, passos que falharam ficam marcados no lugar, cartões de ferramenta com duração, raciocínio recolhido com resumo de uma linha, resultado que abre com o que mudou e não com a narração.
- A biblioteca *Beyond Chat* resume o critério em quatro qualidades: dirigir em tempo real, ver o que o sistema está fazendo, saber o que vem depois, entender por que decidiu isso ([beyondchat.design](https://beyondchat.design/)).
- Conversas ramificadas em árvore ou em canvas existem em pesquisa: CanvasConvo ([arXiv 2605.15848](https://arxiv.org/abs/2605.15848v1)) e ChatGraPhT ([arXiv 2512.22790](https://arxiv.org/abs/2512.22790v1)). A Conversation Tree Architecture isola o contexto por nó ([arXiv 2603.21278](https://arxiv.org/html/2603.21278v1)).

### Outliners (Workflowy, Tana)
- Tudo é um bullet. Qualquer bullet, ao receber zoom, vira uma página inteira. Expandir e recolher controla a densidade, e os breadcrumbs dão o contexto ([Tana](https://outliner.tana.inc/learn/features/outline-editor), [Tana Publish](https://outliner.tana.inc/blog/share-your-thinking-not-just-your-documents-with-tana-publish)).
- Isso é próximo de como se planeja. A hierarquia objetivo → tarefa → passo já é um outline.

### Ferramentas de automação por nós
- No Unreal Blueprints, um fio branco carrega a execução e fios coloridos carregam dados tipados. A execução pode ser vista ao vivo enquanto roda ([documentação Unreal](https://docs.unrealengine.com/4.27/en-US/ProgrammingAndScripting/Blueprints/Scripting)).
- O n8n executa nó a nó e mostra como o número de itens muda a contagem de execuções ([tutorial n8n](https://n8n.io/workflows/6149-learn-n8n-interactively-lesson-1-data-flow-execution-and-debugging/)).
- A lição: **o dado aparece na conexão, não só no nó.** Quem olha vê o que passou de um passo para o outro e quanto.

### Apple
- Princípios: clareza, deferência, profundidade ([resumo](https://superdesign.dev/blog/apple-design-system)).
- Live Activities e Dynamic Island usam apresentações de tamanhos diferentes para a mesma informação: mínima, compacta, expandida. Expande por alerta ou por toque longo ([WWDC26](https://developer.apple.com/videos/play/wwdc2026/223/)). É o mesmo princípio de zoom semântico.
- A diretriz de IA generativa pede que o app deixe claro onde usa IA ([fórum Apple](https://developer.apple.com/forums/thread/799064)).

### Interfaces de cinema
- Quem desenha essas telas diz que tudo deve contar uma história e conduzir o olhar ([entrevista Robyn Haddow](https://nofilmschool.com/storytelling-through-fantasy-user-interfaces)). A Territory Studio descreve o mesmo: a interface existe para explicar o momento da história e apoiar a ação ([Territory](https://territorystudio.com/vision-emotion-and-connection-bringing-data-to-life-through-storytelling/)).
- Elas não precisam funcionar; precisam parecer que funcionam ([udig](https://www.udig.com/insights/blog/legibility-is-the-work-config-2026-day)). A nossa precisa as duas coisas, então o recurso do cinema entra para guiar atenção, não para enfeitar.
- *Minority Report*: o criador da interface partiu de "reger uma orquestra" e a tratou como projeto real de pesquisa ([Wikipedia](https://en.wikipedia.org/wiki/Technologies_in_Minority_Report)). Lição: manipulação direta e espacial.
- *WandaVision*: uma mesa de vidro em camadas, em que a camada certa fica em foco sem esconder a complexidade das outras ([Haddow](https://nofilmschool.com/storytelling-through-fantasy-user-interfaces)). Lição: foco por profundidade.
- *A Chegada*: os logogramas são círculos sem início nem fim, em que a frase inteira aparece de uma vez ([Engadget](https://www.engadget.com/2016-11-14-dissecting-the-alien-language-in-arrival.html), [Lion's Roar](https://www.lionsroar.com/a-zen-decoding-on-the-visual-language-of-arrival/)). Lição: um glifo pode mostrar uma tarefa inteira de uma vez.

### Subagentes
- Quem usa agentes que despacham subagentes pede a mesma coisa: ver a hierarquia. Já existem painéis de comunidade que mostram o agente principal e cada subagente numa árvore ao vivo, com o subagente aninhado sob a chamada de ferramenta que o criou ([multi-agent-tui](https://github.com/mpeng19/multi-agent-tui), [subagent-graph](https://github.com/rakshitgondwal/subagent-graph), [claude-agent-flow](https://github.com/Charlie0113-T/claude-agent-flow)). Uma proposta de dashboard lembra que o agente principal pode abrir vários subagentes em paralelo, cada um com contexto próprio, sem visualização embutida ([ADR](https://github.com/woodrowpearson/claude-code-agent-dashboard-proposal/blob/main/docs/ADR-001-agent-hierarchy-dashboard.md)).
- A Conversation Tree Architecture trata cada nó como um contexto isolado, o que corresponde a um subagente ([arXiv 2603.21278](https://arxiv.org/html/2603.21278v1)).

### Símbolos e infográficos: Isotype
- Otto Neurath e o artista Gerd Arntz criaram nos anos 1920 uma linguagem de pictogramas para comunicar dados sociais e históricos ([Stanford Encyclopedia](https://plato.stanford.edu/archives/win2024/entries/neurath/visual-education.html)). Os princípios que importam aqui são redução e consistência: poucos símbolos, sempre os mesmos, e a quantidade vem de repetir a unidade, não de aumentar o desenho ([Medium](https://medium.com/@sacarvalho.p/understanding-the-language-of-isotype-8e3c7d908bc5), [Eye](https://www.eyemagazine.com/feature/article/talking-pictures1)).

### Semiótica sincrética e linguagem artística
- Na semiótica discursiva (Greimas, Floch), um texto sincrético combina várias linguagens (verbal, visual, gestual, sonora) numa só totalidade de sentido ([Greimas e Courtés, via artigo](https://www.academia.edu/120824132/O_Lugar_Do_Sincretismo_Nas_Linguagens_Multic%C3%B3dicas)). Para a imagem, distingue-se a linguagem figurativa (o que ela representa) da plástica (cor, forma, posição, textura) ([Schapiro e a semiótica visual](https://www.researchgate.net/publication/381480221_Sensory_Qualities_as_Signs_Meyer_Schapiro_as_a_Pioneer_of_the_Semiotics_of_'Visual_Form')).
- O enso e o círculo de tinta de *A Chegada* vêm da caligrafia zen. A equipe evitou as formas geométricas rígidas típicas da ficção científica ([Quora](https://www.quora.com/What-do-linguists-think-of-the-movie-Arrival?top_ans=1477743917207474), fonte de menor autoridade).

### Minimalismo
- *Ma* (間) é o espaço vazio carregado de intenção. O minimalismo japonês não é só "menos coisas": é disciplina de redução com vazio que significa ([Utsubo](https://www.utsubo.com/blog/japanese-web-design-style-guide), [daisyUI](https://trends.daisyui.com/trend/japanese-minimalism/)).
- Dieter Rams: simplicidade, honestidade, contenção ([IxDF](https://ixdf.org/literature/article/dieter-rams-10-timeless-commandments-for-good-design)).
- Calm technology: a atenção do usuário fica na periferia, e a tecnologia passa para o centro só quando precisa. O ponto não é ter menos recursos, é pedir o mínimo de atenção ([Wikipedia](https://en.wikipedia.org/wiki/Calm_technology), [Diplo](https://www.diplomacy.edu/blog/calm-technology-attention-design/)).

Observação: a lista acima é o que consegui confirmar nas fontes. Coisas que uso abaixo por conhecimento próprio, sem fonte aqui: colunas do Finder (Miller columns), tipografia serifada New York da Apple, a lógica de cabeçalhos fixos de seção do SwiftUI.

## A proposta: Trilha

A conversa deixa de ser uma lista de mensagens e vira um **outline vivo de intenções**. Cada pergunta do usuário abre um nó. Dentro dele, o agente constrói uma árvore: objetivo, tarefas, passos. O chat é a página do nó em foco.

### 1. A pergunta não some
O objetivo do turno fica fixo no topo da página, nas palavras do usuário, com um glifo de estado. Os turnos anteriores se dobram numa linha: pergunta, resultado em uma frase, glifo. O histórico passa a ser um outline que se percorre, não uma rolagem.

### 2. Três altitudes (zoom semântico)
| Altitude | Mostra | Quando |
|---|---|---|
| 1. Frase | O objetivo, uma linha de status e o glifo | Menu bar, notificações, painel rápido, live view |
| 2. Mapa | A árvore objetivo → tarefas → passos, com estados | Padrão durante a execução |
| 3. Rastro | Pensamentos, chamadas de ferramenta, saídas | Ao dar zoom num nó |

Teclas `1` `2` `3` mudam a altitude do nó selecionado. Clicar num nó dá zoom nele, com breadcrumbs no topo (Workflowy/Tana). A transição usa `matchedGeometryEffect`.

### 3. Fios que carregam dados
Entre dois passos há uma linha fina que mostra o que o passo anterior produziu: "6 arquivos", "12 resultados", "PDF 2 MB". Clicar no fio abre o dado. Passos em paralelo viram ramos. Enquanto roda, um pulso percorre o fio ativo (Blueprints). Parado ou concluído, o fio fica estático.

Limite do protocolo: o ACP não informa qual passo consumiu a saída de qual. O fio mostra **ordem e produção**, não dependência comprovada. A contagem vem dos campos que a ferramenta devolve (por exemplo `fileCount` do `glob`) ou, na falta deles, do tamanho da saída. O app não deve desenhar uma dependência que ele não sabe que existe.

### 4. Mudança de plano é evento visível
Quando o agente troca de estratégia, o ramo antigo continua na árvore, esmaecido, com a razão em uma linha ("a busca no site falhou, tentando a API"). O novo ramo nasce dali. Passos que falharam ficam no lugar, marcados. Isso responde à pergunta "por que ele fez isso?" sem o usuário reconstruir.

### 5. Pensamento como nota de margem
Pensamentos aparecem como uma linha curta, em tipografia serifada (New York) e tom suave, ao lado do passo. Ações usam a fonte de sistema. A diferença de letra separa o que o agente pensou do que fez, sem rótulos. Passar o mouse expande.

### 6. Resultado primeiro, trabalho depois
Ao terminar, o nó mostra o resultado e o que mudou. A árvore recolhe numa linha que se reabre para auditar. Na saída do usuário que voltou depois de minutos, a primeira coisa vista é o resumo.

### 7. Apontar e perguntar
Clicar num nó e digitar anexa a mensagem àquele nó. O compositor mostra um chip "sobre: passo 3". Uma correção ("mais rápido", "use outra fonte") age sobre o passo escolhido, em vez de virar mais uma mensagem no fim. É a versão do *deictic interaction* do artigo, e a lógica do "reger" de Minority Report.

### 8. O glifo anel
Cada tarefa tem um anel pequeno, inspirado nos logogramas de A Chegada: segmentos são os passos, o preenchimento é o progresso, um segmento tracejado é um passo que mudou de plano. Sem início nem fim, lê-se de uma vez. É a altitude 1: aparece na menu bar, nas notificações e na live view. Precisa de rótulo de acessibilidade completo ("3 de 5 passos, 1 falhou").

### 9. Cinema com disciplina
- Foco por profundidade: o passo em execução fica nítido, os outros recuam (mesa do WandaVision).
- Uma varredura curta de luz ao iniciar uma tarefa (HUD do Taskmaster). Respeita "Reduzir movimento".
- Sem som, sem partículas, sem efeito que não diga o estado.

### 10. Conversas simples continuam simples
Se a resposta é uma frase, não aparece árvore. O guia de padrões avisa: plano de um passo só atrapalha. A Trilha aparece quando há mais de um passo ou quando o usuário dá zoom.

### 11. Compartimentos e desdobramento
A Trilha é feita de **compartimentos**: células fechadas que guardam um pedaço do trabalho. Um compartimento fechado é uma marca só (o anel e uma linha). Abrir revela os compartimentos de dentro, e assim por diante. Complexidade fica guardada, nunca exposta por padrão.

Regras:
- **Simples continua simples.** Uma pergunta com uma resposta é uma célula de uma linha. Não existe árvore até haver mais de um passo.
- **No máximo cinco filhos visíveis por nível.** Mais que isso, o agente agrupa em um compartimento ("12 leituras de arquivo") que se abre sob demanda. Isso respeita o limite de itens que a memória de trabalho segura.
- **Desdobrar é gradual.** Passar o mouse espia. `Espaço` dá uma olhada rápida, como o Quick Look do Finder. `Return` entra no compartimento (zoom). `Esc` volta. Cada nível se abre sem sair do contexto.
- **A atenção abre e fecha sozinha.** Terminou bem: o compartimento dobra e vira uma linha. Falhou, ou precisa de uma decisão: ele se desdobra e pede o centro da atenção. É a regra da calm technology: o que está bem fica na periferia.
- **Cada compartimento é uma fronteira de contexto.** O que está dentro tem memória e permissões próprias. Uma conversa lateral ("e se usássemos outra fonte?") abre um compartimento irmão sem poluir o contexto principal. O usuário pode **promover** uma conclusão de dentro para o nível de cima, e só então ela entra no contexto principal.
- **Simples e complexo coexistem na mesma tela.** Cada nó escolhe a própria altitude. Uma tarefa trivial pode ficar fechada ao lado de uma tarefa difícil aberta em três níveis.

### 12. Subagentes como compartimentos
Quando o agente abre um subagente, nasce um compartimento filho: com o próprio anel, o próprio objetivo (a instrução que recebeu), o próprio rastro e o próprio contexto. O pai mostra só o resumo do filho e o que voltou. Isso responde ao problema de ver "o que cada um está fazendo" sem despejar três transcrições na tela.
- Subagentes em paralelo viram ramos lado a lado, com um fio de dados de volta ao pai. O fio mostra o que cada um devolveu.
- Um subagente externo (`agent_ask`, para Codex ou Claude) tem uma borda diferente, para ficar claro que o trabalho sai do app e quais permissões valem ali.
- O usuário pode entrar no compartimento e conversar com o subagente diretamente (apontar e perguntar).

### 13. Peças visuais: o agente desenha o que explica
O agente pode anexar a um nó uma **peça visual** em vez de texto: diagrama, linha do tempo, infográfico, mapa de relações, comparação. Para isso ser bonito e legível, a peça segue uma gramática fechada, no espírito do Isotype:
- **Vocabulário pequeno e fixo de símbolos** (pessoa, arquivo, lugar, dinheiro, tempo, risco, decisão, fonte). O agente escolhe de uma lista; não inventa ícones. A consistência é o que faz o símbolo ser lido sem legenda.
- **Quantidade por repetição da unidade**, como em Isotype, não por escala do desenho. Cinco arquivos são cinco marcas.
- **Descrição declarativa, desenho nativo.** O agente entrega uma especificação curta (tipo da peça, elementos, relações, ênfase). O app desenha em SwiftUI, com a mesma tipografia, grade e cor do resto. Isso garante estilo coerente, modo escuro, acessibilidade e leitura por VoiceOver. SVG ou HTML livre ficam restritos às janelas de extensão que já existem, com o isolamento delas.
- **Uma ideia por peça.** Se não cabe numa composição simples, são duas peças.
- A peça vive dentro do compartimento: aparece na altitude 2 como miniatura e amplia no zoom.

### 14. Linguagem sincrética, sem enfeite
Cada estado é dito por **vários códigos que dizem a mesma coisa**, de modo que nenhum rótulo é necessário:

| Código | O que diz |
|---|---|
| Forma (o anel e seus segmentos) | quantos passos, quais falharam, o que mudou de plano |
| Valor e peso (claro/escuro, fino/grosso) | o que está em foco e o que recuou |
| Posição e profundidade | hierarquia: o objetivo acima, os filhos abaixo e recuados |
| Tipografia | serifada para pensar, de sistema para agir |
| Movimento | pulso lento enquanto trabalha, quieto ao terminar, uma batida única ao falhar |
| Voz ou som (opcional, o app já tem o companheiro de voz) | a mesma frase de status, falada, quando o usuário não está olhando |

Dois níveis da leitura, como na semiótica visual: o **figurativo** (o símbolo de arquivo, de pessoa) e o **plástico** (cor, forma, posição). O plástico carrega o estado; o figurativo carrega o assunto.

**Minimalismo como regra, não como estilo:**
- Uma única cor de acento, usada só para dizer "preste atenção aqui". O resto é tinta em tons de cinza sobre o material do sistema. Estado nunca depende só de cor: sempre há forma ou peso junto.
- Linhas finas (hairlines), sem caixas e sem cartões dentro de cartões. A separação vem do espaço, ao modo do *ma*: o vazio entre os nós também comunica.
- Nada decorativo. Cada marca na tela diz um estado ou um dado.
- O anel é o único gesto "artístico" fixo: desenhado com a irregularidade leve de um traço de pincel (enso), não como um círculo de vetor perfeito. Pequeno, repetido, reconhecível.
- Referências visuais: o traço do enso e dos logogramas, a clareza das figuras de Arntz, a contenção de Rams.

## Onde estão os dados e como integrar

Esta seção foi escrita depois de rodar o `omp acp` (v19.6.0) direto, com pedidos que exigem plano e subagentes, e de ler o código do app. As capturas reais estão em `docs/fixtures/`.

### O que o OMP envia pelo ACP

| Evento ACP | Conteúdo | O app hoje |
|---|---|---|
| `plan` | Retrato completo da lista a cada mudança: `entries[{content, priority, status}]`. Vem da ferramenta `todo` | **Ignora** |
| Ferramenta `todo` (`tool_call`) | `rawInput.list[{phase, items[]}]`: **fases com itens**, ou seja, dois níveis. O `plan` achata isso e perde a fase. Operações `init` e `done` | Mostra como um passo qualquer |
| `agent_thought_chunk` | Texto do pensamento em pedaços (47 e 153 pedaços nas duas capturas), agrupáveis por `messageId` | **Ignora** |
| `tool_call` e `tool_call_update` | `name`, `title`, `kind` (`read`, `search`, `execute`, `think`, `other`), `status`, `locations`, `rawInput`, `rawOutput`. Em `glob`, `rawOutput.details` traz `fileCount` e `files[]` | Usa, mas achata numa lista |
| `tool_call` do `task` (subagente) | `rawInput.tasks[{name, agent, task, solutionSpace, isolated}]` | Mostra como um passo qualquer |
| `tool_call_update` do `task` | `rawOutput.details.progress[]`, por subagente: `id`, `agent`, `status`, `recentTools[]`, `recentOutput[]`, `toolCount`, `requests`, `tokens`, `cost`, `durationMs`, `resolvedModel`, `contextTokens`, `contextWindow`. Chega repetido, 29 vezes numa captura | Ignora o conteúdo |
| `usage_update` | `used`, `size`, `cost.amount` acumulados da sessão | **Ignora** |
| `session_info_update`, `available_commands_update` | Carimbo de tempo; comandos de barra (`/model`, `/fast` e outros) | Ignora |
| `request_permission` | Pedido de aprovação | Usa (`AgentEntry(.permission)`) |
| Capacidades da sessão (`initialize`) | `fork`, `resume`, `list`, `close` | Não usa |

### Três achados que mudam o plano

1. **A hierarquia de dois níveis existe.** Fase → item vem do `todo`, e o `plan` do ACP não a carrega. O construtor da Trilha lê as duas fontes: o `todo` para a estrutura, o `plan` para o estado atual.
2. **Subagentes existem no OMP, mas hoje o app não os usa, e há um limite de segurança.**
   - Com `--approval-mode write`, o `task` é negado ("Tool call denied by user") sem pedir nada ao cliente. O mesmo acontece em `always-ask` e `always-ask-cached`. Só `yolo` o libera.
   - O OMP tem um ajuste por ferramenta, `tools.approval`. Com `task: allow` num `.omp/config.yml` do projeto, o subagente rodou em modo `write`, sem `yolo` (16 atualizações de progresso, nenhuma negada).
   - **Mas o que o subagente faz por dentro não passa pela aprovação do app.** Num diretório descartável, um subagente criou um arquivo e rodou `bash`, e nenhum pedido de permissão chegou ao cliente. O arquivo foi criado. Liberar o `task` significa que o `ApprovalPolicy` não vê as ações dos subagentes.
   - Não testei se o OMP consegue limitar o subagente a agentes de leitura (como o `scout`) por configuração. O ajuste que encontrei é por nome de ferramenta, não por tipo de agente.
3. **O ACP não diz qual passo usou a saída de qual.** Os "fios com dados" só podem mostrar a ordem e o que cada passo produziu (por exemplo `fileCount`), não uma dependência verdadeira. O documento da proposta prometia mais do que o protocolo entrega, e este é o ajuste.

Não testei o `fork` de sessão. Ele aparece nas capacidades, e é o candidato natural para as conversas laterais (compartimentos com contexto isolado).

### Onde cada coisa vive no código

| Peça | Arquivo | Papel hoje | Papel na Trilha |
|---|---|---|---|
| Recepção dos eventos | `AssistantCore/Agent/AgentSession.swift`, `handleUpdate` | Trata 3 tipos e descarta o resto (`default: break`) | Passa a alimentar também o construtor da Trilha |
| Lista plana | `AgentSession.entries` (`AgentEntry`) | Fonte do chat, do menu bar, do painel rápido, da live view | Continua, sem mudar |
| Renderização do chat | `MacAssistant/AssistantView.swift` (`blocks`, `StepsView`) | Agrupa chamadas de ferramenta consecutivas | Substituída pela `TrailView` |
| Resumo na menu bar | `MenuBarView.swift` (linhas 18 a 101) | Conta passos e aprovações em `entries` | Lê o resumo da Trilha (altitude 1) |
| Painel rápido | `QuickPanel.swift` (`recent`, `startIndex`) | Recorta `entries` | Idem |
| Live view | `LiveView.swift` (linha 221) | Último passo de ferramenta | Idem |
| Orbe da voz | `Companion/PresenceOrb.swift` | Usa `agent.isBusy` | Anel de progresso |
| Notificações | `Notifications.swift`, `AppModel.swift` (`onActivity`) | Texto de cada ação | Texto do nó em foco |
| Histórico | `ActivityLog` (`Activity.jsonl`) | Só texto de eventos | Continua; a Trilha ganha o seu próprio |
| Ferramentas do assistente | `AssistantMCP` (`assistant-mcp`) | Cria extensões, notifica, memória | Ganha `show_figure` |

Um fato que pesa: o app inicia o OMP com `--no-session`, e `newChat()` apaga `entries`. **Não há histórico entre conversas hoje.** "Turnos antigos dobrados" funciona só dentro de uma conversa, até a Trilha ser gravada em disco.

### Arquitetura proposta

```
omp acp ──session/update──► AgentSession.handleUpdate
                              ├─► entries            (como hoje, para os consumidores atuais)
                              └─► TrailBuilder       (novo, em AssistantCore, sem UI)
                                     │
                                     ▼
                                   Trail              (árvore observável: Turn → Node)
                                     ├─► TrailView            altitudes 2 e 3, no AssistantView
                                     ├─► Trail.headline/ring  altitude 1: menu bar, painel rápido,
                                     │                        live view, orbe, notificações
                                     └─► TrailStore           um JSON por turno em Application Support
```

Princípios:
- **A Trilha é uma projeção, não uma substituição.** `entries` continua alimentando tudo o que existe. Cada consumidor migra para a Trilha numa fase própria, e nada quebra no meio.
- **`TrailBuilder` é puro** (eventos entram, árvore sai) e fica em `AssistantCore`, onde os testes já rodam. Os testes alimentam o construtor com as fixtures reais de `docs/fixtures/`. É a diferença entre testar o que o OMP emite de verdade e o que se imagina que ele emite.
- **Estado de cada nó:** `pending`, `running`, `done`, `failed`, `replaced` (plano trocado). `replaced` vem da diferença entre dois retratos do `plan`: item que sumiu ou mudou de texto.
- **Pensamento:** os pedaços com o mesmo `messageId` formam uma nota. O resumo de uma linha vem da primeira frase; um resumo por modelo (`OMPOneShot`, o mesmo do `Narrator`) é opcional, só para notas longas.
- **Subagente:** cada item de `progress[]` vira um nó filho do `task`, com estado, ferramentas recentes, tokens, custo e duração. Os eventos repetidos atualizam o mesmo nó, pelo `id`.
- **Peças visuais:** não existe tipo ACP para isso. O caminho limpo é uma ferramenta nova no `assistant-mcp`, `show_figure(spec)`. O agente a chama, o app lê a especificação na própria `tool_call` e desenha em SwiftUI. O vocabulário de símbolos entra na instrução de sistema (`AgentPrompts.system`).
- **Plano declarado:** o OMP já usa o `todo` com fases por conta própria. A instrução de sistema só precisa reforçar: em tarefas de mais de um passo, declare fases.

### Decisões que preciso de você

1. **Subagentes.** Não é preciso trocar de harness. Liberar o `task` é possível, e o custo é que o trabalho dentro do subagente escapa da aprovação do app. Opções: (a) manter como está, sem subagentes, e fazer as fases 1 a 4 da Trilha; (b) oferecer subagentes como opção desligada por padrão, com o aviso visível na interface de que eles agem fora da sua aprovação. Recomendo (a) agora e (b) depois, se você quiser.
2. **Histórico.** Gravar a Trilha em disco cria o primeiro histórico do app. Isso guarda o conteúdo das conversas no Mac, e pede decidir por quanto tempo e como apagar.

## Fases

| Fase | Entrega | Risco |
|---|---|---|
| 0 | **Feita.** Eventos do ACP registrados e analisados; fixtures em `docs/fixtures/` | Baixo |
| 1 | `TrailBuilder` e `Trail` em `AssistantCore`, testados com as fixtures; depois `TrailView` com objetivo fixo, turnos dobrados e resultado primeiro. `entries` continua | Médio |
| 2 | Três altitudes, zoom, breadcrumbs | Médio |
| 3 | Fios com dados, planos substituídos, notas de margem | Alto |
| 4 | Glifo anel na menu bar, notificações e live view; apontar e perguntar | Médio |
| 5 | Compartimentos de subagentes (contexto próprio, promover conclusão) e desdobramento por atenção | Alto |
| 6 | Peças visuais: vocabulário de símbolos, especificação declarativa, desenho nativo | Alto |

Cada fase deixa o chat utilizável. A fase 1 já resolve a queixa principal.

## Riscos e decisões em aberto

- **Complexidade visual.** Árvore demais cansa. Por isso a conversa simples continua simples e o padrão é a altitude 2, não a 3.
- **Plano que o agente inventa.** Se o plano exibido não corresponde ao que ele faz, a interface engana. Os passos devem vir de eventos reais, não de texto gerado depois.
- **Acessibilidade.** Um outline mapeia bem para VoiceOver. O anel e os fios precisam de descrição em texto.
- **Estilo consistente.** Se o agente puder desenhar livremente, a beleza some. A gramática fechada de símbolos e o desenho nativo existem por isso, ao custo de menos liberdade expressiva.
- **Minimalismo e descoberta.** Ocultar complexidade demais esconde recursos. A regra é: o que importa agora aparece, o resto está a um gesto de distância e sempre sinalizado por um indício discreto (o anel muda, a linha ganha um ponto).
- **Substituir ou alternar.** Proponho substituir o chat atual, com um modo "linear" nas configurações para quem preferir.
