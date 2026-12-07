"""Sprint 4 - saldo que realmente pode ser gasto agora.

Quando uma agencia vota SIM para um debito no 2PC, ela RESERVA o valor: o dinheiro
continua na conta (`saldo`), mas nao pode ser gasto por outra operacao ate a
transacao terminar. O que pode ser gasto e o saldo disponivel.
"""

from src.models.conta import Conta


def saldo_disponivel(conta: Conta) -> float:
    return conta.saldo - conta.reservado
