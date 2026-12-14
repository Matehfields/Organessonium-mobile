# Índice hierárquico e seriais de pasta

Este documento descreve o protocolo atual de metadados do Organessonium. Ele é independente da interface e da plataforma: qualquer cliente compatível deve usar os mesmos identificadores, mensagens e regras de atualização.

## 1. Objetivo

A biblioteca não é materializada como uma lista global de arquivos na interface. Cada pasta física possui um thread de metadados e um serial `.bin` individual. A raiz pode ser renderizada a partir do seu serial enquanto a reconciliação inicial dos threads alcançáveis ocorre em segundo plano.

A fonte remota de cada lista é o thread daquela pasta. O serial é um cache persistente validado por SHA-256, usado para renderização rápida e leitura sob demanda.

## 2. Destinos do Discord

A configuração exige quatro destinos no mesmo servidor do bot:

| Destino | Tipo | Responsabilidade |
| --- | --- | --- |
| `names` | canal de texto | um mapping `folderIndex` por pasta, com localização e descritor do serial |
| `files` | fórum | payloads, chunks, previews e threads de arquivos |
| `folders` | fórum | um post/thread por pasta física, com os metadados dos filhos imediatos |
| `serial` | canal de texto | um anexo binário por serial de pasta, incluindo `favorites` |

O bot precisa criar, ler, editar e apagar mensagens, criar posts no fórum `folders`, arquivar threads inativos, renomear ou apagar seus threads quando uma pasta muda, e enviar ou substituir anexos no canal `serial`.

Nenhum token, senha ou ID privado faz parte deste documento.

## 3. Mappings em `names`

`names` contém uma mensagem JSON do bot para cada pasta física, com `entryType: "folderIndex"` e `schemaVersion: 2`. O cliente pagina o canal, mantém o mapping mais novo de cada `folderId` em memória durante a sessão e usa o ID da própria mensagem para atualizá-lo ou removê-lo. O ID da mensagem não faz parte do JSON.

```json
{
  "schemaVersion": 2,
  "entryType": "folderIndex",
  "folderId": "folder_a",
  "threadId": "234567890",
  "serialMessageId": "345678901",
  "serialSha256": "<64 caracteres hexadecimais>"
}
```

Cada mapping contém:

| Campo | Obrigatório | Significado |
| --- | --- | --- |
| `folderId` | sim | identidade estável da pasta |
| `threadId` | sim | thread do fórum `folders` que contém os filhos imediatos |
| `serialMessageId` | junto com `serialSha256` | mensagem do canal `serial` que contém o `.bin` |
| `serialSha256` | junto com `serialMessageId` | SHA-256 dos bytes exatos do `.bin` |

`root` precisa ter mapping de thread. `synchronized` é materializada com seu próprio mapping quando a sincronização de dispositivos precisar dela. `favorites` continua virtual na interface; quando seu serial precisa ser espelhado, o aplicativo cria um thread de índice reservado e um mapping válido, sem publicar uma entrada de pasta visível. O nome de um post não é usado para resolver uma pasta. `folderId` e `threadId` permanecem estáveis em renomes e movimentos.

Os mappings são atualizados em fila serializada. Uma alteração de serial substitui somente a mensagem da pasta afetada e mantém o par `serialMessageId` e `serialSha256` consistente. Uma criação ou exclusão afeta somente a mensagem da pasta correspondente.

O manifesto agregado v1 de índices publicado por versões móveis anteriores permanece legível. A criação de uma pasta pode adicionar seu mapping ao manifesto existente, preservando os outros registros. A conversão para v2 usada em outras mutações publica os mappings cifrados antes de retirar a mensagem antiga. Metadados legados diretamente em `names` podem ser hidratados pela referência existente após a tentativa no thread do pai.

## 4. Fórum `folders`

Cada pasta física, incluindo `root` e `synchronized`, possui um post/thread no fórum `folders`.

A primeira mensagem do post é apenas um marcador de controle:

```json
{
  "schemaVersion": 2,
  "entryType": "folderIndexHeader",
  "folderId": "folder_a",
  "parentFolderId": "root",
  "name": "Fotos"
}
```

Ela não é uma entrada de arquivo nem de pasta e é ignorada pela listagem normal. As demais mensagens do thread usam o formato de metadados já existente do Organessonium e representam somente os filhos diretos da pasta.

Exemplo:

```text
root thread
  Documentos/
  Fotos/
  arquivo.txt

Fotos thread
  2026/
  imagem.jpg
```

O thread de `Fotos` nunca contém recursivamente os itens de `Fotos/2026`. Para navegar até `Fotos/2026`, o cliente usa o `folderId` presente na entrada filha e abre o serial dessa pasta no cache; o thread é reconciliado durante a varredura inicial ou por uma atualização explícita.

`namesMessageId` em um resumo serial é o ID da mensagem de metadados dentro do thread da pasta pai. Para hidratar detalhes, o cliente consulta o thread e a mensagem e confirma a identidade do item. Os leitores de manutenção/lixeira conservam a localização alternativa em `names` para referências legadas, sem fallback depois de falha criptográfica.

## 5. Metadados de arquivo e pasta

O formato de `MetadataEntry` é preservado. Arquivos mantêm referências para thread de payload, partes, tamanho, preview, versões e criptografia. Pastas mantêm seu `folderId`, nome, pai e cor opcional.

O JSON lógico schemaVersion 2 é transportado no envelope autenticado `organessonium-metadata` V1 do desktop. `names`, cabeçalhos de posts, filhos, legendas de seriais e rótulos de payload recebem a mesma camada criptográfica. Metadados pequenos ficam inline; os maiores usam `metadata.json`. Os títulos de novos posts são aleatórios e opacos. Uma renomeação explícita também torna opaco o título legado, sem alterar o nome lógico cifrado. Leituras não renomeiam posts.

`MetadataCodec` separa leitura legada e `EncryptedMetadataCodecV1`. O protocolo criptográfico completo está no `implementation.md` do repositório desktop; `migration.md` é o registro compartilhado de compatibilidades. Falhas de chave, keyCheck, autenticação, versão, UTF-8 ou Base64 são erros explícitos, não pastas vazias nem gatilhos de reconstrução. Arquivos apresenta um painel de erro quando a pasta não pode ser lida; a shell informa a categoria. O codec não registra documentos descriptografados.

Os mappings são a fonte de verdade para `threadId` de uma pasta. Uma entrada de pasta recebida do thread do pai é associada ao `threadId` correspondente em memória antes de chegar à interface. O caminho e o nome são atributos de apresentação, não identidade.

## 6. Serial individual por pasta

Cada pasta possui um anexo `.bin` independente no canal `serial`. `favorites` possui seu próprio serial virtual e plano. Não existe serial monolítico da biblioteca.

O conteúdo lógico usa `OSER` v3 para publicação, dentro de `folderSerialData` cifrado no envelope V1. Cada filho contém:

| Campo | Significado |
| --- | --- |
| `id`, `namesMessageId`, `parentFolderId` | identidade e localização da mensagem de metadados |
| `name`, `threadId`, `type`, `uploadedAt` | resumo para listagem e navegação |
| `mimeType`, `previewMessageId` | referências para cards e previews; tamanho individual vem da hidratação de metadados |
| `encryption`, `folderColor`, `deviceType`, `favorite` | propriedades já usadas pelo aplicativo |

Versões binárias 1 a 4 continuam legíveis. A versão experimental 4 acrescenta `sizeBytes` individual; v3 conserva os tamanhos nos agregados. Novas publicações usam somente v3, sem mudar bytes de um serial legado lido sem alterações.

A legenda da geração no canal `serial` inclui `entryType: folderSerial`, `folderId`, SHA-256, `name` e `folderName`. O mapping aponta diretamente para a mensagem. O hash cobre os bytes exatos do anexo `serial.bin`, incluindo o envelope quando cifrado. O cliente valida a legenda, o hash, o envelope e a identidade e o tipo OSER antes de aceitar o cache. Legendas legadas continuam legíveis.

O cache local fica em `OrganessoniumSerials/downloaded/` e conserva os bytes recebidos, incluindo o envelope. Cada substituição escreve um temporário cifrado com flush antes de substituir o `.bin`. Reconciliação sem mudança lógica ignora `generatedAt` e reutiliza os bytes e o checksum anterior, sem gerar outro nonce. Um erro temporário, timeout, 429 ou falha criptográfica não transforma uma cópia válida em uma pasta vazia.

## 7. Agregados

O serial sempre armazena os filhos imediatos da pasta. Seu agregado contém contagens e tamanho dos filhos diretos e pode incorporar agregados de subpastas que já estejam carregadas. Quando a lista direta não muda, os agregados com descendentes são preservados. Os agregados diretos são recalculados dos metadados, inclusive quando só o tamanho muda.

Na abertura, o resumo percorre os seriais de `root` e das raízes presentes `trash` e `synchronized`. Cada pasta é visitada uma vez por ID e contribui com seu agregado direto. O tamanho inclui os arquivos, suas versões mantidas e as prévias 480p de cada versão. Miniaturas, links técnicos, Favoritos e o journal ficam fora do total. O OSER v3 conserva o tamanho no agregado. A interface exibe a contagem em andamento e retém o último total completo quando um ramo está pendente.

Uma varredura por vez compara os seriais com os metadados dos índices mapeados. Ela valida cabeçalho, thread, pai e identidade. O reparo preserva filhos pendentes até comprovar seu novo pai ou a remoção da thread correspondente. Antes da publicação, confere o mapping, a revisão da mensagem mais recente e as operações locais. Depois de verificar o anexo publicado e confirmar o mapping, instala o cache. A tela de auditoria mostra itens encontrados, seriais corrigidos e pendências.

## 8. Inicialização

1. Carregar configurações e componentes essenciais.
2. Ler a raiz e os seriais locais das pastas alcançáveis. Essa é a única etapa da atualização de abertura que mostra progresso.
3. Exibir a raiz, a quantidade de itens e o armazenamento usado a partir do cache.
4. Conferir em segundo plano os descritores de `names` e baixar os seriais ausentes ou com SHA-256 diferente. Autenticar o conteúdo antes de atualizar o cache.
5. Depois da conferência dos seriais, percorrer os metadados dos threads alcançáveis de Arquivos e Dispositivos, inclusive quando todos os checksums coincidirem. Persistir correções e atualizar os totais da biblioteca ao concluir a leitura. As etapas remotas não mostram progresso nem mensagem de conclusão.

A raiz é exibida sem esperar toda a varredura. O serial virtual `favorites` continua sendo carregado sob demanda; a árvore física `synchronized` também é percorrida na varredura inicial para alimentar Dispositivos.

## 9. Navegação e cache

Ao entrar em uma pasta, o cliente:

1. usa o `folderId` da entrada selecionada;
2. consulta os mappings em memória para obter o `threadId` e descritor do serial;
3. carrega o `.bin` dessa pasta do cache ou da mensagem apontada;
4. mostra os filhos conhecidos imediatamente;
5. se não houver serial disponível, recupera apenas o índice daquela pasta, reutilizando sua reconciliação em andamento quando existir;
6. atualiza a tela quando os filhos da pasta estiverem disponíveis.

Aberturas repetidas reutilizam o serial em cache sem reler o thread de metadados. Uma lista com serial válido, inclusive vazio, não aguarda a varredura inicial. Essa varredura verifica e atualiza os seriais em segundo plano, sem fornecer uma lista global para a interface. As reconciliações em andamento são deduplicadas por `folderId`. Atualizações de Dispositivos causadas por mudanças no estado carregado releem apenas esse estado, sem iniciar uma atualização remota. A atualização manual verifica os seriais e seus checksums primeiro. A leitura de mensagens fica em segundo plano; operações de escrita e a recuperação de uma pasta sem serial conservam a reconciliação direta.

## 10. Favoritos

`favorites` continua virtual na interface. Seu serial é carregado somente quando a aba de Favoritos é aberta ou quando o usuário altera explicitamente o favorito de um item. Quando esse serial precisa ser publicado, o cliente cria um thread de índice reservado e seu mapping, sem adicionar uma entrada de pasta na raiz.

Depois que o serial virtual foi solicitado, a reconciliação de uma pasta atualiza incrementalmente somente os itens favoritos daquela pasta. Se a mensagem desse serial tiver sido removida e não houver cópia local, abrir Favoritos reconstrói o índice uma vez a partir dos metadados dos threads de pastas, limitado pelos workers do perfil de desempenho e retendo em memória apenas os itens favoritos. Fora dessa recuperação explícita, não há varredura de todos os threads para reconstruir Favoritos.

A lista de Favoritos é independente da lista de Arquivos. Abrir uma prévia atualiza o cache de detalhes sem carregar a pasta física na lista de Arquivos. A listagem de uma pasta usa `parentFolderId`; um caminho de apresentação ausente no serial virtual não transforma o item em filho da raiz.

## 11. Sincronização em segundo plano

A varredura secundária reconcilia os threads alcançáveis após a abertura, após atualizações manuais e a cada 15 minutos enquanto o coordenador do aplicativo estiver ativo. Ela não prolonga o refresh de Arquivos; o drawer mantém a contagem da biblioteca durante a leitura. Depois disso, uploads manuais adicionam ou substituem somente a entrada enviada no serial local do pai. Exclusões enfileiradas retiram os itens de seus seriais locais, preservando os checkpoints de retomada. A verificação dos metadados ocorre em segundo plano somente nos pais envolvidos que continuam existentes, seguida da publicação dos seriais correspondentes. A publicação de uma exclusão aguarda sua conclusão no Discord. Não há atualização global após essas operações, e a navegação não inicia outra varredura de metadados. O backup da galeria publica os seriais da pasta do dispositivo e da raiz `synchronized` apenas ao terminar a fila, inclusive em segundo plano. A criação de uma pasta de dispositivo nesse fluxo adia o serial vazio inicial até essa conclusão. O backup não usa o conjunto histórico de pastas tocadas por uploads nem reconcilia o serial virtual de Favoritos.

A atualização manual compara os checksums dos seriais locais com os descritores remotos e baixa somente os seriais alterados ou ausentes. Somente o indicador de refresh acompanha essa etapa, sem mensagem de sucesso e sem aguardar a varredura de mensagens. Abrir o resumo da biblioteca pode agendar a contagem secundária em segundo plano. A publicação de cada serial usa o índice atualizado em memória, sem forçar uma nova leitura de todos os mappings. O cache local permanece visível durante indisponibilidade do Discord, e erros de rede não são interpretados como exclusão remota.

As requisições REST usam o controle preventivo compartilhado por token no mesmo isolate, com uma quota global conservadora e quotas por bucket/recurso principal aprendidas dos cabeçalhos do Discord. Respostas HTTP 429 respeitam `retry_after` ou o cabeçalho de limite recebido, com no máximo seis novas tentativas; downloads do CDN mantêm um cooldown separado. As filas de atualização dos mappings e de publicação de seriais evitam escrita concorrente no mesmo recurso.

## 12. Operações de escrita

As operações reutilizam o pipeline existente de payload, criptografia, upload, preview e metadados. A mudança fica limitada à localização do metadado e aos seriais afetados.

As alterações locais são ordenadas por pasta para preservar uploads simultâneos. Os demais filhos e suas referências de prévia permanecem no serial; contagens completas já conhecidas recebem somente a diferença entre os filhos diretos antes e depois da alteração. Uma verificação iniciada antes de uma alteração local não substitui a tela com uma resposta antiga. Um serial sem alterações não recria os cards, e a verificação em segundo plano não mostra loading em uma pasta já carregada. Se não houver cache, o cliente recupera os metadados dessa pasta em vez de criar um serial parcial.

| Operação | Alterações remotas |
| --- | --- |
| Criar arquivo | cria o payload existente, adiciona metadado no thread do pai e atualiza apenas o serial do pai |
| Enviar à Lixeira | preserva payload, publica metadado com recuperação no índice `trash`, remove o metadado de origem e atualiza os seriais envolvidos |
| Restaurar | publica no índice do pai original válido ou `root`, omite `trash`, remove o metadado da Lixeira e atualiza os seriais envolvidos |
| Apagar arquivo permanentemente | após confirmação, remove payload e metadado do thread do pai e atualiza o serial do pai |
| Renomear arquivo | substitui a mensagem de metadado no thread do pai e atualiza o serial do pai |
| Mover arquivo | cria o metadado no thread de destino, remove o do pai anterior e atualiza os dois seriais |
| Criar pasta | grava a intenção local, confirma a thread no fórum, o serial vazio quando solicitado e o mapping, depois confirma a entrada no pai e atualiza o serial do pai em segundo plano |
| Renomear pasta | preserva `folderId` e `threadId`, atualiza o nome cifrado no pai, usa um título opaco no post e atualiza o serial do pai |
| Mover pasta | preserva `folderId`, `threadId`, serial e descendentes, move somente a entrada entre os threads dos pais e atualiza os dois seriais dos pais |
| Apagar pasta permanentemente | processa os arquivos descendentes, confirma o histórico de cada pasta vazia, retira sua entrada do pai e preserva thread, mapping e serial remoto para recuperação |

A exclusão definitiva de pasta exige vazio comprovado no histórico. Filhos, metadados ilegíveis ou acesso indeterminado bloqueiam a retirada da entrada no pai. A rotina retém a infraestrutura da pasta porque a verificação não impede uma publicação concorrente de outro cliente após a última leitura.

Ao excluir uma mensagem de metadados, HTTP 400 com código Discord 50083 desarquiva o thread da pasta pai e repete o DELETE uma vez. A fila local de exclusão preserva checkpoints para retomada. Limpar um erro no histórico grava `hiddenFromHistory` no lote pendente, mantendo a retomada sem recriar o card depois de reabrir o aplicativo.

### Lixeira compatível com o desktop

O acesso lateral **Lixeira** abre um índice independente com `folderId: "trash"`, caminho lógico `/@trash`, mapping v2 em `names` e post `folderIndexHeader` no fórum `folders`, criado na primeira abertura ou envio. Não há card dessa pasta técnica em `root`. O serial usa **OSER v3**, `Kind = Folder`, pai `root` e nome `trash`, dentro do transporte cifrado; a mesma versão é publicada nos demais seriais novos. A infraestrutura e o serial vazio permanecem após retirar o último item.

O metadado completo recebe `parentFolderId: "trash"` e `trash: {originalParentFolderId, deletedAt}`, com data UTC. A operação conserva chunks, posts de payload, criptografia, versões, timestamps, preview, favorito, cor e tipo de dispositivo. Uma intenção local permite confirmar a publicação no destino antes de remover a origem. Se a resposta da remoção se perder, o serviço relê a mensagem de origem e preserva o destino. O JSON completo é lido pelo pai atual e `namesMessageId`, preservando campos de extensão. Metadados antigos diretamente em `names` exigem o serial existente do pai para preservar os outros filhos.

Pastas enviadas movem somente seu metadado no pai e o pai do seu serial; descendentes mantêm IDs e relações. Seriais existentes têm apenas o anexo substituído e o hash do mapping atualizado. O cache válido persiste entre execuções e precede a reconciliação remota. Atualizar/F5, inclusive Ctrl+F5, reconciliam a árvore da Lixeira sem remover payloads.

Restaurar exige um filho direto de `trash`. O pai original é resolvido pela cadeia de IDs dos seriais; se ausente ou dentro da árvore da Lixeira, usa `root`. O objeto `trash` é omitido do JSON restaurado. Uma pasta ativa com o mesmo nome bloqueia a operação, enquanto pastas com nomes iguais na Lixeira permanecem independentes por ID. Arquivos, Favoritos, Dispositivos, busca e seletores de destino excluem a árvore por ancestralidade e caminho. Favoritos preserva a marca remota e recupera sua visibilidade após restaurar.

Delete normal é recuperável; na Lixeira, Delete apenas informa que o item já está lá. Shift+Delete e **Apagar permanentemente** exigem confirmação. A exclusão definitiva processa arquivos antes de pastas e não remove o índice de uma pasta enquanto restarem filhos. Não há expiração automática, criação de pastas ou upload na Lixeira.

## 13. Falhas e inconsistências

| Situação | Comportamento |
| --- | --- |
| mapeamento ausente ou inválido | a operação da pasta falha de forma explícita, sem procurar post pelo nome |
| mensagem ou thread inexistente | o erro é distinguido de uma falha de rede e não apaga o cache local |
| serial ausente ou corrompido | a pasta é reconciliada pelo thread correspondente e um novo serial pode ser publicado |
| metadado filho inválido | o item inválido é ignorado; os outros filhos continuam disponíveis |
| timeout, conexão indisponível ou 429 | cache local continua utilizável; a fila existente respeita o erro transitório e tenta novamente conforme a política atual |
| duas atualizações da mesma pasta | a deduplicação de reconciliação e as filas de escrita preservam uma ordem única |

## 14. Preparação manual do servidor

Antes de executar esta arquitetura em um servidor existente:

1. Crie ou separe os canais `names` e `serial` como canais de texto.
2. Crie ou separe os fóruns `files` e `folders`.
3. Conceda ao bot as permissões descritas na seção 2.
4. Organize manualmente os dados do servidor no novo layout. `names` deve conter um mapping `folderIndex` v2 para cada pasta; cada pasta deve possuir um thread no fórum `folders` e seu mapping deve apontar para ele.
5. Configure no aplicativo os quatro IDs ou os quatro nomes dos canais.

Não há migração automática, leitor do antigo catálogo global, fallback, conversor ou execução paralela desses layouts. O leitor do manifesto agregado v1 permanece restrito a dados de versões móveis anteriores. O cliente novo grava mappings v2.

## 15. Limitações atuais

- A leitura de `names` pagina os mappings e mantém somente o registro mais novo por `folderId`; o crescimento do canal acompanha a quantidade de pastas.
- Um mapping é pequeno e é publicado como JSON inline. Um cliente deve continuar aceitando `metadata.json` caso um mapping futuro precise ultrapassar o limite de mensagem.
- A varredura inicial e a atualização manual podem demorar proporcionalmente ao número de pastas. Listas com serial disponível aparecem sem aguardar a varredura; uma pasta sem serial aguarda somente a recuperação do seu índice.
- A exclusão de uma pasta só é segura quando a listagem direta confirma que ela está vazia.
