"""Sprint 4, Parte A - estado duravel da agencia.

Tudo que precisa sobreviver a uma queda (contas, reservas e o estado das
transacoes distribuidas) vive em UM unico arquivo por agencia. Assim, uma mudanca
de saldo e a mudanca do estado da transacao que a causou sao gravadas juntas, ou
nenhuma das duas e.

A gravacao e atomica: escreve num arquivo temporario, forca a gravacao em disco
(fsync) e so entao troca o nome para o arquivo definitivo com os.replace, que e
atomico. Se a agencia cair no meio, sobra no disco ou o arquivo antigo inteiro ou
o novo inteiro - nunca um JSON pela metade.

Concorrencia: como no resto do projeto, tudo roda num unico event loop. salvar()
e sincrono (nao tem await), entao nenhuma outra corrotina intercala no meio de
uma gravacao.
"""

import json
import os

from src import config
from src.models.conta import Conta


class EstadoDuravel:
    def __init__(self, id_agencia: int, pasta: str | None = None) -> None:
        pasta = pasta or config.DATA_DIR
        os.makedirs(pasta, exist_ok=True)
        self.caminho = os.path.join(pasta, f"estado-agencia-{id_agencia}.json")
        # Os dicionarios nunca sao trocados por outros (so alterados), porque o
        # app.state guarda referencia para eles.
        self.contas: dict[int, Conta] = {}
        self.coordenacoes: dict[str, dict] = {}
        self.participacoes: dict[str, dict] = {}
        self.carregar()

    def carregar(self) -> None:
        if not os.path.exists(self.caminho):
            return
        with open(self.caminho, encoding="utf-8") as arquivo:
            dados = json.load(arquivo)
        self.contas.update({c["id"]: Conta.de_dict(c) for c in dados.get("contas", [])})
        self.coordenacoes.update(dados.get("coordenacoes", {}))
        self.participacoes.update(dados.get("participacoes", {}))

    def salvar(self) -> None:
        dados = {
            "contas": [c.para_persistir() for c in self.contas.values()],
            "coordenacoes": self.coordenacoes,
            "participacoes": self.participacoes,
        }
        temporario = self.caminho + ".tmp"
        with open(temporario, "w", encoding="utf-8") as arquivo:
            json.dump(dados, arquivo, ensure_ascii=False)
            arquivo.flush()
            os.fsync(arquivo.fileno())
        os.replace(temporario, self.caminho)
