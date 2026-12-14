"""Module edits for bench_splash: instruction, original, and exact source substitution.

A syntax tree comparison checks the whole returned module, not whitespace.
These are lookup-heavy tasks, not generation from scratch.
"""

EDITS = (
    ('page_events', 'Rename the page_size parameter to limit and update its uses inside page_events. Leave the call in the assertion positional.', '''from collections import defaultdict
from datetime import date


def group_events(events):
    grouped = defaultdict(list)
    for event in events:
        key = date.fromisoformat(event['date'])
        grouped[key].append(event['name'])
    return dict(sorted(grouped.items()))


def page_events(events, page, page_size=25):
    if page < 1 or page_size < 1:
        raise ValueError('positive page and size required')
    start = (page - 1) * page_size
    return events[start:start + page_size]


def event_titles(events):
    return [event['name'].strip() for event in events if event['name'].strip()]


rows = [{'date': '2026-01-02', 'name': 'Lunch'}, {'date': '2026-01-01', 'name': 'Breakfast'}]
assert page_events(rows, 2, 1) == [rows[1]]
assert event_titles(rows) == ['Lunch', 'Breakfast']
''', 'page_size', 'limit'),
    ('export_rows', 'Change the CSV column name total_cents to amount_cents everywhere, including the header assertion.', '''import csv
import io
from decimal import Decimal, ROUND_HALF_UP


def cents(value):
    return int((Decimal(str(value)) * 100).quantize(Decimal('1'), rounding=ROUND_HALF_UP))


def export_rows(orders):
    stream = io.StringIO(newline='')
    columns = ['order_id', 'currency', 'total_cents']
    writer = csv.DictWriter(stream, fieldnames=columns)
    writer.writeheader()
    for order in orders:
        if order.get('cancelled'):
            continue
        writer.writerow({
            'order_id': order['id'],
            'currency': order.get('currency', 'USD'),
            'total_cents': cents(order['total']),
        })
    return stream.getvalue()


assert export_rows([]).strip() == 'order_id,currency,total_cents'
assert export_rows([{'id': 17, 'total': '4.995'}]).splitlines()[1] == '17,USD,500'
''', 'total_cents', 'amount_cents'),
    ('merge_slots', 'Keep adjacent intervals separate. Change only the overlap comparison, from less than or equal to strictly less than.', '''from dataclasses import dataclass


@dataclass(frozen=True, order=True)
class Slot:
    start: int
    end: int

    def __post_init__(self):
        if self.start >= self.end:
            raise ValueError('invalid interval')

    @property
    def minutes(self):
        return self.end - self.start


def merge_slots(slots):
    result = []
    for slot in sorted(slots):
        if result and slot.start <= result[-1].end:
            last = result.pop()
            result.append(Slot(last.start, max(last.end, slot.end)))
        else:
            result.append(slot)
    return result


def occupied_minutes(slots):
    return sum(slot.minutes for slot in merge_slots(slots))


assert merge_slots([Slot(5, 10), Slot(2, 8)]) == [Slot(2, 10)]
assert occupied_minutes([Slot(1, 5), Slot(5, 10)]) == 9
''', 'slot.start <=', 'slot.start <'),
)
