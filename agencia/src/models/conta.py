"""Entidade de dominio: a conta bancaria mantida por uma agencia."""

from dataclasses import dataclass


@dataclass
class Conta:
    """Conta bancaria sob responsabilidade desta agencia.

    Sprint 4: a conta deixou de viver so na memoria. Ela e persistida em disco por
    services/armazenamento.py e ganhou o campo `reservado`: o valor travado por
    transacoes 2PC que votaram SIM para um debito e ainda nao terminaram.
    """

    id: int
    nome_aluno: str
    saldo: float = 0.0
    reservado: float = 0.0

    @property
    def disponivel(self) -> float:
        return self.saldo - self.reservado

    def para_dict(self) -> dict:
        return {
            "id": self.id,
            "nomeAluno": self.nome_aluno,
            "saldo": self.saldo,
            "reservado": self.reservado,
            "disponivel": self.disponivel,
        }

    def para_persistir(self) -> dict:
        return {
            "id": self.id,
            "nomeAluno": self.nome_aluno,
            "saldo": self.saldo,
            "reservado": self.reservado,
        }

    @classmethod
    def de_dict(cls, dados: dict) -> "Conta":
        return cls(
            id=int(dados["id"]),
            nome_aluno=dados["nomeAluno"],
            saldo=float(dados["saldo"]),
            reservado=float(dados.get("reservado", 0.0)),
        )
