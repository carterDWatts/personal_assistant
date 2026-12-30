"""Calendar commitments are made by the live conversation, never by extraction."""
import asyncio
from dataclasses import replace
from datetime import datetime, time, timedelta
from zoneinfo import ZoneInfo

from engine import config
from engine.db import jsonb
from engine.integrations import calendar, google
from engine.tools import ToolError, _obj, _s


BLOCKS = {
    'type': 'array', 'minItems': 1, 'maxItems': 12,
    'description': 'Every agreed timed block for this plan. Use the saved calendar routing. '
                   'Include event_id and current etag for an existing occurrence.',
    'items': _obj({key: calendar.string for key in
                   ('calendar_id', 'title', 'start', 'end', 'event_id', 'etag')},
                  ['calendar_id', 'title', 'start', 'end'])
}


def pending(map_):
    return map_.rows("""select p.id,p.version,p.item,p.day,c.requested,c.receipts
        from memory.plan_calendar c join memory.plans p on p.id=c.plan_id
        where c.verified_at is null and p.superseded_by is null and p.status='planned'
        and p.day>=current_date order by p.day,p.id""")


def validate_blocks(blocks, day):
    starts = set()
    for block in blocks:
        if ('event_id' in block) != ('etag' in block):
            raise ToolError('Read the existing event and supply both event_id and etag.')
        calendar.fields(block)
        start = datetime.fromisoformat(block['start'])
        if start.astimezone(ZoneInfo(config.TIMEZONE)).date() != day:
            raise ToolError('The start must fall on the plan day in local time.')
        key = (block['calendar_id'], block.get('event_id') or (block['title'].casefold(), start))
        if key in starts:
            raise ToolError('Include each calendar block only once.')
        starts.add(key)


def resolve(block, day):
    """Identify an existing occurrence before writing. Never guess which event to move."""
    if 'event_id' in block:
        current = calendar.event(block)
        if current.get('id') != block['event_id'] or current.get('recurrence') or current.get('status') == 'cancelled':
            raise ToolError('Select an active occurrence, not the series or a cancelled event.')
        if current.get('summary') != block['title']:
            raise ToolError('Use the exact existing event title when rescheduling a plan.')
        if at_time(current, block):
            return current  # A previous attempt may have committed before disconnecting.
        if current.get('etag') != block['etag']:
            raise ToolError('This event changed. Read it before rescheduling.')
        if current.get('attendees'):
            raise ToolError('Use the dedicated calendar tool for changes involving guests.')
        return None

    midnight = datetime.combine(day, time.min, ZoneInfo(config.TIMEZONE))
    found = calendar.search({'calendar_id': block['calendar_id'], 'start': midnight.isoformat(),
                             'end': (midnight + timedelta(days=1)).isoformat()})
    matching = [e for e in found['items'] if e.get('status') != 'cancelled'
                and e.get('summary', '').strip().casefold() == block['title'].strip().casefold()]
    if found.get('nextPageToken') or len(matching) > 1 or matching and not at_time(matching[0], block):
        raise ToolError('Inspect the calendar and provide the existing occurrence ID and etag to avoid a duplicate.')
    return matching[0] if matching else None


def at_time(event, block):
    return all('dateTime' in event.get(key, {}) and
               datetime.fromisoformat(event[key]['dateTime']) == datetime.fromisoformat(block[key])
               for key in ('start', 'end'))


def write_block(block):
    if 'event_id' in block:
        return calendar.verified_update({**block, 'scope': 'occurrence',
                                         'changes': {k: block[k] for k in ('start', 'end')}})
    return google.verified_create(block)


async def apply_blocks(db, row, blocks, message_id, before_tool):
    # Validate targets before the first mutation, then checkpoint each independent readback.
    targets = [await asyncio.to_thread(resolve, block, row['day']) for block in blocks]
    receipts = []
    for block, existing in zip(blocks, targets):
        if before_tool:
            await before_tool()
        if not db.value('select 1 from memory.plans p join memory.plan_calendar c on c.plan_id=p.id '
                        'where p.id=%s and p.version=%s and p.superseded_by is null and c.message_id=%s',
                        (row['id'], row['version'], message_id)):
            raise ToolError('The plan changed. Reconcile it with the calendar before continuing.')
        if existing:
            event = await asyncio.to_thread(calendar.verify_event, block, existing['id'],
                {**calendar.fields(block), 'summary':existing['summary']})
        else:
            event = await asyncio.to_thread(write_block, block)
        receipts.append({'calendar_id':block['calendar_id'], 'event_id':event['id'],
                         'title':event['summary'], 'start':event['start'], 'end':event['end']})
        if not db.execute("""update memory.plan_calendar c set receipts=%s,
                verified_at=case when %s then clock_timestamp() end
                from memory.plans p where c.plan_id=p.id and p.id=%s and c.message_id=%s
                and p.version=c.plan_version and c.plan_version=%s and p.superseded_by is null""",
                (jsonb(receipts), len(receipts)==len(blocks), row['id'], message_id, row['version'])):
            raise ToolError('The plan changed during calendar verification. Reconcile it before continuing.')
    return {**row, 'calendar':'verified', 'events':receipts}


def with_calendar(spec, tools, before_tool):
    """Only extend the foreground tools. Stage all blocks before the first network call."""
    props = {**spec.schema['properties'], 'calendar_blocks': BLOCKS,
             'unscheduled': _s('Only for an untimed commitment, an undecided time, or an explicit request to keep it off the calendar.',
                               enum=['untimed', 'undecided', 'user_declined'])}

    async def save(args):
        blocks = args.get('calendar_blocks', [])
        if blocks and args.get('unscheduled'):
            raise ToolError('Choose scheduled blocks or an unscheduled plan.')
        db = tools.map
        with db.conn.transaction():
            row = await spec.fn({k: v for k, v in args.items() if k not in ('calendar_blocks', 'unscheduled')})
            live = row['status'] == 'planned' and row['day'] >= tools.event_time().date()
            if blocks and not live:
                raise ToolError('Only schedule accepted plans for today or a future day.')
            if not live or not tools.message_id or not db.value(
                    "select role='user' from memory.messages where id=%s", (tools.message_id,)):
                if blocks:
                    raise ToolError('Scheduling requires an active user request.')
                return row
            previous = db.row('select * from memory.plan_calendar where plan_id=%s for update', (row['id'],))
            if previous and previous['requested'] and not previous['verified_at']:
                if len(blocks) < len(previous['requested']) and args.get('unscheduled') != 'user_declined':
                    raise ToolError('Reconcile the entire pending set. Include already verified blocks for readback.')
            if args.get('unscheduled'):
                db.execute('delete from memory.plan_calendar where plan_id=%s and verified_at is null', (row['id'],))
                return {**row, 'calendar': 'unscheduled; no calendar change was made'}
            if not blocks and not {'day', 'item', 'status'}.intersection(args):
                return row
            validate_blocks(blocks, row['day'])
            db.execute("""insert into memory.plan_calendar(plan_id,plan_version,message_id,requested)
                values(%s,%s,%s,%s) on conflict(plan_id) do update set
                plan_version=excluded.plan_version,message_id=excluded.message_id,requested=excluded.requested,
                receipts='[]',verified_at=null""", (row['id'], row['version'], tools.message_id, jsonb(blocks)))

        if not blocks:
            return {**row, 'calendar': 'PENDING. Use plan_update with this version and all calendar_blocks '
                    'before advancing. If genuinely untimed or undecided, specify unscheduled.'}

        return await apply_blocks(db, row, blocks, tools.message_id, before_tool)

    return replace(spec, schema={**spec.schema, 'properties':props}, fn=save,
                   description=spec.description + ' For a planned item include calendar_blocks for all agreed times '
                   'or unscheduled when appropriate. A pending plan is not scheduled. To retry, read the plan and use plan_update.')
