# Instalação de estação (painel só nesta máquina)

A estação é o pgwho para uma pessoa só: o painel abre apenas na própria máquina, a instalação usa pouco dela e quase não tem acesso a ela. É o perfil indicado para o seu computador e para testar a edição Pessoal. A instalação de servidor é a da equipe: o painel abre pela rede, tem HTTPS, atualização pela tela e leitura do servidor.

A edição (Pessoal, Pro, Enterprise) não depende do perfil: a licença é ativada na tela nos dois. O que depende do acesso ao Docker e ao servidor fica de fora na estação, em qualquer edição: o WatchShell, as abas Servidor e Containers do System Health e o log dos containers. Essas telas dizem isso e mostram o comando para trocar para servidor (abaixo).

## Instalar

Requisitos:
- Docker com o Compose 2.24 ou mais novo: Docker Desktop (macOS e Windows), OrbStack ou Colima (macOS), ou Docker Engine com o pacote `docker-compose-plugin` do repositório oficial do Docker (Linux). As distribuições Linux mais antigas trazem um Compose 2.17 ou 2.21, que não serve.
- 2 CPUs e 4 GB disponíveis para o Docker. No Docker Desktop, isso fica em Settings › Resources.

Numa pasta sua, por exemplo `~/pgwho`:

```bash
mkdir -p ~/pgwho && cd ~/pgwho
curl -fsSL https://raw.githubusercontent.com/wislanmoraes/pgwho-client/main/install.sh | bash
```

- **No seu computador** (macOS, Docker Desktop, OrbStack ou WSL), o instalador já instala a estação, sem perguntas.
- **Num Linux**, ele pergunta como você vai abrir o painel: só nesta máquina (estação, o padrão) ou de outros computadores pela rede (servidor). Sem terminal para perguntar, instala a estação.

Para pular a pergunta, use `bash -s -- --estacao` ou `bash -s -- --servidor` no fim do comando. A instalação gera as senhas e escolhe a primeira porta livre a partir de 8432. No fim, mostra o endereço (`http://127.0.0.1:<porta>`) e a senha inicial do `admin`; o primeiro acesso pede uma senha nova.

**Windows:** instale o Docker Desktop com a integração com o WSL2 ligada e rode os comandos acima no terminal do WSL (Ubuntu), numa pasta do Linux, como `~/pgwho`. Não use uma pasta do disco do Windows (`/mnt/c/...`): o instalador recusa.

**Numa máquina remota** (uma VM ou um servidor acessado por SSH), o painel da estação responde só nela. Abra um túnel a partir do seu computador e use o endereço no seu navegador:

```bash
ssh -L 8432:127.0.0.1:8432 usuario@endereco-da-maquina
```

O fim da instalação mostra esse comando com a porta certa.

## O que esta instalação acessa na máquina

- **Porta:** só `127.0.0.1:<porta>`. O painel não responde para a rede.
- **Containers:** sobem só o banco interno (TimescaleDB), o backend e o painel. O atualizador e o HTTPS da instalação de servidor não sobem.
- **Sem o socket do Docker:** o backend não consegue criar nem controlar containers.
- **Sem o sistema de arquivos da máquina:** nada de `/`, `/proc` ou `/sys`. O backend só enxerga, em leitura, o volume do próprio banco, para mostrar o disco livre.
- **Sem root:** o backend roda com o usuário da imagem e sem capabilities.
- **Rede:** o pgwho se conecta às instâncias PostgreSQL que você cadastrar e, para a licença, ao servidor de licenças. Mais nada.

Se a instalação subir sem essas restrições, o backend se recusa a subir e diz no log como corrigir. Isso acontece quando alguém roda `docker compose -f docker-compose.client.yml up`, que ignora o arquivo da estação.

Não abra a porta editando o compose ou o `.env`: o `./update.sh` regrava o compose, e o painel da estação não tem HTTPS. Para a equipe abrir pela rede, troque para servidor (abaixo).

## Cuidados

- **Use disco cifrado** (FileVault, BitLocker ou LUKS). As senhas das instâncias cadastradas ficam guardadas cifradas, mas a chave fica no `.env`, ao lado delas. Quem tiver o disco tem as duas.
- **Cadastre as instâncias com um usuário só de leitura** (`pg_monitor`). O formulário de cadastro mostra o SQL. Nunca use um superusuário.
- **O pgwho volta a se conectar às instâncias toda vez que o computador liga,** em qualquer rede em que ele estiver. Para parar: `docker compose stop`. Para voltar: `docker compose start`.
- **Disco:** de 1,5 GB (3 instâncias tranquilas) a 5 GB (instâncias movimentadas), com os 7 dias de histórico da edição Pessoal. Algumas tabelas guardam mais que isso, e uma edição com mais dias de histórico ocupa mais.

## Trocar de perfil

Na pasta da instalação, rode o instalador de novo com o outro perfil:

```bash
curl -fsSL https://raw.githubusercontent.com/wislanmoraes/pgwho-client/main/install.sh | bash -s -- --servidor   # ou --estacao
```

Ele mostra o perfil atual e pede confirmação. A troca mantém o banco (instâncias, histórico, usuários, alertas), a licença e os segredos do `.env`. Para servidor, pergunta o domínio (HTTPS) e a porta; para estação, para e remove o atualizador e o HTTPS. Sem a flag, o instalador nunca troca o perfil de uma instalação existente.

## Atualizar

Na pasta da instalação:

```bash
./update.sh
```

Na estação não há atualizador. O ícone de atualização no topo da tela mostra a versão instalada e avisa quando há uma nova, mas, em vez do botão "Atualizar agora", mostra este comando para copiar.

## Remover

Na pasta da instalação:

```bash
docker compose down -v   # apaga os containers e o volume do banco (histórico, instâncias, usuários)
```

Depois, apague a pasta.
