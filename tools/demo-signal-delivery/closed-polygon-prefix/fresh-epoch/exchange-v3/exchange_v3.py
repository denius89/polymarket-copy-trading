"""Narrow Protocol V2 BUY support for the closed Polygon pair."""
from fractions import Fraction
import re

EXCHANGE_V3 = '0xe3333700ca9d93003f00f0f71f8515005f6c00aa'
RATE = Fraction(1, 20)
SDK = 'https://github.com/Polymarket/py-sdk/blob/c2b3b96806e2ee576b170f55876a4dfd58642f52/src/polymarket/environments.py'
CONTRACT = 'https://polygonscan.com/address/' + EXCHANGE_V3 + '#code'


def positions_for(token):
    """Return canonical condition and outcome IDs for binary/neg-risk V2."""
    if not isinstance(token, str) or not re.fullmatch(r'[1-9][0-9]{0,77}', token):
        return None
    position = int(token)
    if position >> 248 not in (1, 2) or (position & 255) not in (0, 1):
        return None
    base = position & ~255
    return f'0x{base:064x}', [str(base), str(base + 1)]


def fee_micros(gross, shares):
    price = gross / shares
    if not 0 < price < 1:
        raise ValueError('Invalid ExchangeV3 price')
    micros = shares * RATE * price * (1 - price) * 1_000_000
    return (micros // 10) * 10
