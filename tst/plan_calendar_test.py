from datetime import datetime, time, timezone
from unittest.mock import patch
from zoneinfo import ZoneInfo

from engine import config, plan_calendar, routine
from engine.engine import Session
from engine.integrations import calendar, google
from engine.runtime import Event
from engine.tools import Tools, run
from tst.helpers import FakeRuntime, FakeTerminal, MapTest, say


class Calendar:
    """Google transport stub. Mutations and the subsequent GET are independent."""
    def __init__(self):
        self.events = {}
        self.writes = []
        self.fail_read = None

    def request(self, method, path, params=None, body=None, headers=None):
        if method == 'GET' and path.endswith('/events'):
            return {'items': list(self.events.values())}
        key = body['id'] if method == 'POST' else path.rsplit('/', 1)[1]
        if method == 'GET':
            event = self.events[key]
            if event['summary'] == self.fail_read:
                return {**event, 'end':event['start']}
            return event
        if method == 'PATCH':
            assert headers['If-Match'] == self.events[key]['etag']
        else:
            assert method == 'POST' and key not in self.events
        self.writes.append((method, key))
        self.events[key] = {**self.events.get(key, {}), **body, 'etag':'new'}
        return self.events[key]


def use(name, **args):
    async def execute(runtime):
        content, failed = await run(runtime.tools[name], args)
        return Event('tool_result', name=name, payload={'content':content, 'is_error':failed})
    return execute


class PlanCalendarTest(MapTest):
    def setUp(self):
        super().setUp()
        self.google = Calendar()
        self.enterContext(patch.object(google, '_request', self.google.request))
        self.today = self.map.value('select current_date')
        self.io = FakeTerminal([])

    def block(self, title, hour, **extra):
        def instant(h):
            local = datetime.combine(self.today, time(h), ZoneInfo(config.TIMEZONE))
            return local.astimezone(timezone.utc).isoformat()
        return dict(title=title, calendar_id='personal', start=instant(hour), end=instant(hour+1), **extra)

    def session(self, script):
        self.runtime = FakeRuntime(script)
        session = Session(self.map, self.runtime, self.io, 'test', auto_memory=False)
        self.run_async(session.open('morning', begin_morning=False))
        self.active = session
        return session

    def tearDown(self):
        try:
            if hasattr(self, 'active'):
                self.run_async(self.active.close())
        finally:
            super().tearDown()

    def test_plan_only_reply_is_withheld_and_fixed_on_the_same_spoken_turn(self):
        lunch = self.block('Lunch', 12)
        gym = self.block('Gym', 13, event_id='gym', etag='old')
        self.google.events['gym'] = dict(id='gym', etag='old', **calendar.fields(self.block('Gym', 17)))
        session = self.session([
            [use('routine_progress', steps=['Today', 'News']),
             use('plan_add', day='today', item='Lunch then gym'),
             use('routine_progress', completed_step='Today'),
             Event('text', text='All set!'), say('All set!')],
            [use('plan_update', plan_id=1, version=1, note='Confirmed', calendar_blocks=[lunch,gym]),
             use('routine_progress', completed_step='Today'), say('Lunch at noon, gym at one.')]
        ])
        self.run_async(session.send("My day is completely planned with lunch at noon and the gym at one.", speech=True))
        self.assertEqual(''.join(self.io.out), 'Lunch at noon, gym at one.')
        self.assertEqual(len(self.runtime.sent), 2)
        self.assertEqual(self.map.value("select count(*) from memory.messages where role='user'"), 1)
        self.assertEqual(self.map.value("select count(*) from memory.messages where role='assistant'"), 1)
        self.assertEqual([m for m,_ in self.google.writes], ['POST','PATCH'])
        self.assertEqual(self.google.events['gym']['start']['dateTime'], gym['start'])
        self.assertEqual(self.map.value('select status from memory.plans'), 'planned')
        self.assertEqual(self.map.value('select jsonb_array_length(receipts) from memory.plan_calendar where verified_at is not null'), 2)
        self.assertEqual(routine.progress(self.map, session.routine_id)['current'], 'News')

    def test_partial_readback_blocks_navigation_and_retry_reuses_both_events(self):
        blocks = [self.block('Lunch',12), self.block('Walk',14)]
        self.google.fail_read = 'Walk'
        session = self.session([[use('routine_progress', steps=['Today','News']),
                                 use('plan_add', day='today', item='Lunch then walk', calendar_blocks=blocks),
                                 say('Your day is planned.')]])
        self.run_async(session.send('Schedule both.'))
        self.assertNotIn('Your day is planned.', self.io.out)
        self.assertIsNone(session.pause_anchor)
        self.assertEqual(len(plan_calendar.pending(self.map)[0]['receipts']), 1)
        self.assertFalse(self.run_async(routine.steer(session.tools, session.routine_id, 'next')))
        _, failed = self.run_async(run(self.runtime.tools['routine_progress'], {'finish':True}))
        self.assertTrue(failed)
        self.assertEqual(routine.progress(self.map,session.routine_id)['current'], 'Today')
        self.google.fail_read = None
        self.runtime.script.append([use('plan_update',plan_id=1,version=1,note='Retry',calendar_blocks=blocks),
                                    say('Verified both.')])
        self.run_async(session.send('Retry the calendar.'))
        self.assertIn('Unverified calendar changes', self.runtime.sent[-1])
        self.assertEqual(len(self.google.writes), 2)
        self.assertEqual(plan_calendar.pending(self.map), [])

    def test_invalid_second_block_prevents_first_mutation(self):
        blocks = [self.block('Lunch',12), self.block('Gym',14,event_id='gym')]
        session = self.session([[use('plan_add', day='today', item='Both', calendar_blocks=blocks),say('Done.')]])
        self.run_async(session.send('Schedule both'))
        self.assertFalse(self.google.writes)
        self.assertFalse(self.map.value('select count(*) from memory.plans'))
        self.assertNotIn('Done.', self.io.out)

    def test_unscheduled_proposals_and_background_extraction_cannot_book(self):
        session = self.session([[use('plan_add', day='today',item='Maybe go shopping', status='proposed'),
                                 use('plan_add', day='today',item='Call home', unscheduled='untimed'),
                                 say('I’ll leave the times open.')]])
        self.run_async(session.send('Maybe later.'))
        memory = Tools(self.map, 'memory-worker')
        spec = next(s for s in memory.specs() if s.name=='plan_add')
        _, failed = self.run_async(run(spec, dict(day='today', item='Coffee', calendar_blocks=[self.block('Coffee',13)])))
        self.assertTrue(failed)
        self.assertFalse(self.google.writes)
        self.assertEqual(plan_calendar.pending(self.map), [])

    def test_same_name_elsewhere_in_day_needs_an_explicit_move(self):
        self.google.events['gym'] = dict(id='gym', etag='old', **calendar.fields(self.block('Gym',17)))
        session = self.session([[use('plan_add', day='today', item='Gym',calendar_blocks=[self.block('Gym',13)]),
                                 say('Done.')]])
        self.run_async(session.send('Move the gym to one.'))
        self.assertFalse(self.google.writes)
        self.assertTrue(plan_calendar.pending(self.map))

    def test_refreshed_event_must_match_the_target_and_instant(self):
        block = self.block('Gym', 13)
        event = {'id':'gym', **calendar.fields(block)}
        self.google.events['gym'] = event
        expected = calendar.fields(block)
        expected['start']['dateTime'] = datetime.fromisoformat(block['start']).isoformat().replace('+00:00', 'Z')
        self.assertEqual(calendar.verify_event(block, 'gym', expected), event)
        for changed in ({'id':'other'}, {'status':'cancelled'}, {'summary':'Walk'}, {'end':event['start']}):
            self.google.events['gym'] = {**event, **changed}
            with self.assertRaises(google.ToolError):
                calendar.verify_event(block, 'gym', expected)

    def test_wrong_calendar_response_does_not_reach_voice(self):
        self.google.fail_read = 'Lunch'
        session = self.session([[use('google_calendar_create_event', **self.block('Lunch',12)),
                                 Event('text', text='Done'), say('Done')]])
        self.run_async(session.send('Schedule lunch at noon.', speech=True))
        self.assertNotIn('Done', ''.join(self.io.out))
        self.assertEqual(len(self.google.writes), 1)

    def test_delete_requires_an_absent_or_cancelled_event(self):
        event = dict(id='gym', etag='old', **calendar.fields(self.block('Gym', 17)))
        args = {'event_id':'gym', 'etag':'old', 'scope':'occurrence'}
        with patch.object(google, '_request', side_effect=[event, {}, event]):
            with self.assertRaises(google.ToolError):
                calendar.verified_delete(args)
        with patch.object(google, '_request', side_effect=[event, {}, google.GoogleRequestError(410)]):
            self.assertEqual(calendar.verified_delete(args)['status'], 'cancelled')

    def test_proposal_and_automatic_turn_cannot_authorize_a_calendar_write(self):
        blocks = [self.block('Museum', 14)]
        session = self.session([
            [use('plan_add', day='today', item='Museum', status='proposed', calendar_blocks=blocks),
             say('How about the museum?')],
            [use('plan_add', day='today', item='Museum', calendar_blocks=blocks), say('A suggestion.')]
        ])
        self.run_async(session.send('Any ideas?'))
        self.run_async(session.send('Begin the morning session.', role='system'))
        self.assertEqual(self.google.writes, [])
        self.assertEqual(plan_calendar.pending(self.map), [])

    def test_partial_retry_cannot_drop_unverified_blocks(self):
        self.google.fail_read = 'Walk'
        blocks = [self.block('Lunch',12), self.block('Walk',14)]
        session = self.session([[use('plan_add', day='today', item='Lunch then walk', calendar_blocks=blocks),
                                 say('All done.')]])
        self.run_async(session.send('Schedule both'))
        _, failed = self.run_async(run(self.runtime.tools['plan_update'],
                                       dict(plan_id=1, version=1, note='Retry', calendar_blocks=blocks[:1])))
        self.assertTrue(failed)
        self.assertEqual(len(plan_calendar.pending(self.map)[0]['requested']), 2)

    def test_stale_etag_and_guests_cannot_be_overwritten_by_a_plan(self):
        block = self.block('Gym', 13, event_id='gym', etag='old')
        for extra in ({'etag':'new'}, {'etag':'old','attendees':[{'email':'other@example.org'}]}):
            self.google.events['gym'] = dict(id='gym', **calendar.fields(self.block('Gym', 17)), **extra)
            with self.assertRaises(google.ToolError):
                plan_calendar.resolve(block, self.today)
        self.assertFalse(self.google.writes)

    def test_no_tool_or_availability_read_cannot_confirm_scheduling(self):
        read = Event('tool_result', name='google_calendar_events', payload={'content':'{"calendars":[]}'})
        session = self.session([[read, say('Your day is planned.')], [say('All set.')]])
        self.run_async(session.send('My day is completely planned. Lunch at noon.'))
        self.assertEqual(len(self.runtime.sent), 2)
        self.assertIn('haven’t verified', self.io.out[0])

    def test_queued_job_is_not_a_finished_job(self):
        session = self.session([[Event('tool_result', name='job_start', payload={'content':'{"status":"queued"}'}),
                                 say('Research completed.')]])
        self.run_async(session.send('Start the research.'))
        self.assertEqual(self.io.out, ['That work is still queued.'])

    def test_unverified_reminder_cannot_be_promised(self):
        session = self.session([[say('I’ll remind you.')], [say('Done.')]])
        self.run_async(session.send('Remind me to call home.'))
        self.assertEqual(len(self.runtime.sent),2)
        self.assertNotIn('Done.',self.io.out)
        self.assertNotIn('I’ll remind you.',self.io.out)

    def test_alarm_and_mail_draft_are_not_delivery_receipts(self):
        session = self.session([
            [Event('tool_result', name='timer_set', payload={'content':'{"id":"1","alarm_ready":false}'}), say('Timer set.')],
            [Event('tool_result', name='google_mail_draft', payload={'content':'{"needs_review":true,"draft":{"id":"d"}}'}), say('I sent it.')]
        ])
        self.run_async(session.send("Set a timer."))
        self.run_async(session.send("Send an email."))
        self.assertIn('hasn’t confirmed',self.io.out[0])
        self.assertIn('review',self.io.out[1])
        self.assertEqual(self.map.value("select payload->'email_drafts' from memory.messages where role='assistant' order by id desc limit 1"),['d'])
