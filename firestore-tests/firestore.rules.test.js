'use strict';

// Firestore Emulator tests for /firestore.rules (revision 4).
// Run from the repository root (see the README block at the bottom of this file).

const fs = require('node:fs');
const path = require('node:path');
const { describe, it, before, beforeEach, after } = require('node:test');
const {
  initializeTestEnvironment,
  assertFails,
  assertSucceeds,
} = require('@firebase/rules-unit-testing');
const {
  doc,
  getDoc,
  setDoc,
  updateDoc,
  deleteDoc,
  deleteField,
  collection,
  query,
  where,
  getDocs,
  arrayUnion,
} = require('firebase/firestore');

const RULES_PATH = path.resolve(__dirname, '..', 'firestore.rules');

let env;

const alice = () => env.authenticatedContext('alice').firestore();
const bob = () => env.authenticatedContext('bob').firestore();
const anon = () => env.unauthenticatedContext().firestore();
const seed = (fn) => env.withSecurityRulesDisabled((ctx) => fn(ctx.firestore()));

const TODAY = '2026-11-19';
const gid = (date, idx = 0, prefix = 'software_engineer_se_f_01') => `${prefix}_${date}_${idx}`;
const GOAL_ID = gid(TODAY);
const ISO_NOW = () => new Date().toISOString();

const goal = (over = {}) => ({
  id: GOAL_ID,
  uid: 'alice',
  title: '🌱 Start small — Practice one exercise',
  category: 'Practice',
  date: TODAY,
  isCompleted: false,
  xpReward: 15,
  linkedSkill: 'Programming Fundamentals',
  careerId: 'software_engineer',
  ...over,
});

const evidence = (over = {}) => ({
  eventId: 'lesson:l1',
  eventType: 'lesson',
  careerId: 'software_engineer',
  topic: 'Level 1',
  correct: null,
  xp: 0,
  metadata: { lessonId: 'l1' },
  recordedAt: ISO_NOW(),
  ...over,
});

const profile = (over = {}) => ({
  uid: 'alice',
  name: 'Alice',
  email: 'alice@example.com',
  phone: '+910000000000',
  city: 'Pune',
  bio: '',
  skills: [],
  appliedJobs: 0,
  completedSteps: 0,
  xpPoints: 0,
  createdAt: new Date(),
  updatedAt: new Date(),
  ...over,
});

const manyFields = (n, prefix = 'f') => {
  const o = {};
  for (let i = 0; i < n; i += 1) o[`${prefix}${i}`] = i;
  return o;
};

describe('firestore.rules', () => {
  before(async () => {
    env = await initializeTestEnvironment({
      projectId: 'demo-career-guide',
      firestore: { rules: fs.readFileSync(RULES_PATH, 'utf8') },
    });
  });

  after(async () => {
    await env.cleanup();
  });

  beforeEach(async () => {
    await env.clearFirestore();
  });

  // ────────────────────────────────────────────────────────────────────
  describe('users/{uid}', () => {
    it('owner can create a profile with xpPoints 0', async () => {
      await assertSucceeds(setDoc(doc(alice(), 'users/alice'), profile()));
    });

    it('a profile without a uid field is still accepted (legacy documents)', async () => {
      const p = profile();
      delete p.uid;
      await assertSucceeds(setDoc(doc(alice(), 'users/alice'), p));
    });

    it('owner cannot create a profile with starting XP', async () => {
      await assertFails(setDoc(doc(alice(), 'users/alice'), profile({ totalXp: 50 })));
      await assertFails(setDoc(doc(alice(), 'users/alice'), profile({ xpPoints: 3000 })));
      await assertFails(
        setDoc(doc(alice(), 'users/alice'), profile({ totalGoalsCompleted: 5 }))
      );
    });

    it("cannot create another user's profile", async () => {
      await assertFails(setDoc(doc(bob(), 'users/alice'), profile()));
    });

    it('the stored uid field cannot be spoofed on create or changed on update', async () => {
      await assertFails(setDoc(doc(alice(), 'users/alice'), profile({ uid: 'bob' })));
      await seed((db) => setDoc(doc(db, 'users/alice'), profile()));
      await assertFails(updateDoc(doc(alice(), 'users/alice'), { uid: 'bob' }));
    });

    it('owner can update profile fields', async () => {
      await seed((db) => setDoc(doc(db, 'users/alice'), profile()));
      await assertSucceeds(updateDoc(doc(alice(), 'users/alice'), { bio: 'Hello', city: 'Delhi' }));
      await assertSucceeds(updateDoc(doc(alice(), 'users/alice'), { appliedJobs: 3 }));
    });

    it('owner cannot change server-owned XP fields', async () => {
      await seed((db) => setDoc(doc(db, 'users/alice'), profile({ totalXp: 100, totalGoalsCompleted: 2 })));
      await assertFails(updateDoc(doc(alice(), 'users/alice'), { totalXp: 5000 }));
      await assertFails(updateDoc(doc(alice(), 'users/alice'), { xpPoints: 5000 }));
      await assertFails(updateDoc(doc(alice(), 'users/alice'), { totalGoalsCompleted: 99 }));
      await assertFails(updateDoc(doc(alice(), 'users/alice'), { totalXp: deleteField() }));
    });

    it('oversized profile fields are rejected', async () => {
      await seed((db) => setDoc(doc(db, 'users/alice'), profile()));
      await assertFails(updateDoc(doc(alice(), 'users/alice'), { bio: 'x'.repeat(1001) }));
      await assertFails(updateDoc(doc(alice(), 'users/alice'), { name: 'n'.repeat(101) }));
    });

    it('the user document is limited to 80 fields', async () => {
      await assertFails(setDoc(doc(alice(), 'users/alice'), profile(manyFields(90))));
      await seed((db) => setDoc(doc(db, 'users/alice'), profile()));
      await assertFails(updateDoc(doc(alice(), 'users/alice'), manyFields(90)));
    });

    it('other users and anonymous callers cannot read', async () => {
      await seed((db) => setDoc(doc(db, 'users/alice'), profile()));
      await assertSucceeds(getDoc(doc(alice(), 'users/alice')));
      await assertFails(getDoc(doc(bob(), 'users/alice')));
      await assertFails(getDoc(doc(anon(), 'users/alice')));
    });

    it('nobody can delete the user document from the client', async () => {
      await seed((db) => setDoc(doc(db, 'users/alice'), profile()));
      await assertFails(deleteDoc(doc(alice(), 'users/alice')));
    });
  });

  // ────────────────────────────────────────────────────────────────────
  describe('server-owned goal ledgers', () => {
    it('copilot_goal_template_events: owner can read, nobody can write or delete', async () => {
      const p = 'users/alice/copilot_goal_template_events/t1';
      await seed((db) => setDoc(doc(db, p), { careerId: 'software_engineer', date: TODAY, xp: 15 }));
      await assertSucceeds(getDoc(doc(alice(), p)));
      await assertFails(getDoc(doc(bob(), p)));
      await assertFails(deleteDoc(doc(alice(), p)));
      await assertFails(updateDoc(doc(alice(), p), { xp: 0 }));
      await assertFails(
        setDoc(doc(alice(), 'users/alice/copilot_goal_template_events/t2'), { xp: 15 })
      );
    });

    it('copilot_goal_events: owner can read, nobody can write', async () => {
      const p = 'users/alice/copilot_goal_events/e1';
      await seed((db) => setDoc(doc(db, p), { xp: 15 }));
      await assertSucceeds(getDoc(doc(alice(), p)));
      await assertFails(setDoc(doc(alice(), 'users/alice/copilot_goal_events/e2'), { xp: 15 }));
      await assertFails(deleteDoc(doc(alice(), p)));
    });
  });

  // ────────────────────────────────────────────────────────────────────
  describe('zero-XP evidence events', () => {
    const base = 'users/alice/copilot_learning_progress/software_engineer/events';

    it('owner can create valid zero-XP lesson/project/application/interview evidence', async () => {
      await assertSucceeds(setDoc(doc(alice(), `${base}/lesson:l1`), evidence()));
      await assertSucceeds(
        setDoc(
          doc(alice(), `${base}/project:myproj`),
          evidence({
            eventId: 'project:myproj',
            eventType: 'project',
            metadata: { projectId: 'myproj', totalProjects: 3, currentProjectId: 'p2' },
          })
        )
      );
      await assertSucceeds(
        setDoc(
          doc(alice(), `${base}/jobApplication:j1`),
          evidence({
            eventId: 'jobApplication:j1',
            eventType: 'jobApplication',
            metadata: { jobId: 'j1', state: 'applied' },
          })
        )
      );
      await assertSucceeds(
        setDoc(
          doc(alice(), `${base}/interview:i1`),
          evidence({
            eventId: 'interview:i1',
            eventType: 'interview',
            metadata: { score: 82.5, interviewId: 'i1' },
          })
        )
      );
    });

    it('job-offer evidence is allowed in copilot_job_offer_events (no careerId)', async () => {
      const e = evidence({
        eventId: 'jobOffer:o1',
        eventType: 'jobOffer',
        metadata: { offerId: 'o1', jobId: 'j1' },
      });
      delete e.careerId;
      await assertSucceeds(setDoc(doc(alice(), 'users/alice/copilot_job_offer_events/jobOffer:o1'), e));
    });

    it('XP-bearing events and quiz/challenge/goal events are denied', async () => {
      await assertFails(setDoc(doc(alice(), `${base}/lesson:l2`), evidence({ eventId: 'lesson:l2', xp: 10 })));
      await assertFails(
        setDoc(
          doc(alice(), `${base}/quiz:c:0`),
          evidence({ eventId: 'quiz:c:0', eventType: 'quiz', xp: 10, correct: true })
        )
      );
      await assertFails(
        setDoc(doc(alice(), `${base}/goal:g1`), evidence({ eventId: 'goal:g1', eventType: 'goal' }))
      );
    });

    it('reserved gateway project ids cannot be pre-created', async () => {
      const id = 'project:software_engineer_level1_lesson2';
      await assertFails(
        setDoc(doc(alice(), `${base}/${id}`), evidence({ eventId: id, eventType: 'project' }))
      );
    });

    it('eventType must match the id prefix', async () => {
      await assertFails(
        setDoc(doc(alice(), `${base}/lesson:l9`), evidence({ eventId: 'lesson:l9', eventType: 'project' }))
      );
    });

    it('shape checks: extra field, wrong eventId, wrong careerId', async () => {
      await assertFails(setDoc(doc(alice(), `${base}/lesson:a`), evidence({ eventId: 'lesson:a', bonus: 1 })));
      await assertFails(setDoc(doc(alice(), `${base}/lesson:b`), evidence({ eventId: 'lesson:zzz' })));
      await assertFails(
        setDoc(doc(alice(), `${base}/lesson:c`), evidence({ eventId: 'lesson:c', careerId: 'ai_engineer' }))
      );
    });

    it('metadata: only known keys with short string / number / bool values', async () => {
      const put = (id, metadata) =>
        setDoc(doc(alice(), `${base}/lesson:${id}`), evidence({ eventId: `lesson:${id}`, metadata }));
      await assertSucceeds(put('m1', {}));
      await assertSucceeds(put('m2', { lessonId: 'l1', totalLessons: 10, currentLevelTitle: 'Basics' }));
      await assertSucceeds(put('m3', { state: 'applied', score: 91.5 }));
      await assertFails(put('m4', { unknownKey: 'x' }));
      await assertFails(put('m5', manyFields(13, 'k')));
      await assertFails(put('m6', { lessonId: 'x'.repeat(201) }));
      await assertFails(put('m7', { lessonId: { nested: 'x' } }));
      await assertFails(put('m8', { lessonId: ['a', 'b'] }));
      await assertFails(
        setDoc(doc(alice(), `${base}/lesson:m9`), evidence({ eventId: 'lesson:m9', metadata: 'not-a-map' }))
      );
    });

    it('correct must be null, absent or a boolean; topic is length limited', async () => {
      await assertSucceeds(
        setDoc(doc(alice(), `${base}/lesson:c1`), evidence({ eventId: 'lesson:c1', correct: false }))
      );
      await assertFails(
        setDoc(doc(alice(), `${base}/lesson:c2`), evidence({ eventId: 'lesson:c2', correct: 'yes' }))
      );
      await assertFails(
        setDoc(doc(alice(), `${base}/lesson:c3`), evidence({ eventId: 'lesson:c3', topic: 't'.repeat(301) }))
      );
    });

    it('recordedAt must be a real ISO-8601 timestamp', async () => {
      const put = (id, recordedAt) =>
        setDoc(doc(alice(), `${base}/lesson:${id}`), evidence({ eventId: `lesson:${id}`, recordedAt }));
      await assertSucceeds(put('t1', '2026-11-19T11:30:00.123456')); // Dart local time
      await assertSucceeds(put('t2', '2026-11-19T06:00:00.000Z')); // UTC
      await assertSucceeds(put('t3', '2028-02-29T23:59:59+05:30')); // leap day + offset
      await assertFails(put('t4', 'yesterday'));
      await assertFails(put('t5', '2026-02-30T10:00:00.000Z'));
      await assertFails(put('t6', '2026-13-01T10:00:00.000Z'));
      await assertFails(put('t7', '2026-11-19T25:00:00.000Z'));
      await assertFails(put('t8', '2026-11-19'));
      await assertFails(put('t9', 12345));
      const missing = evidence({ eventId: 'lesson:t10' });
      delete missing.recordedAt;
      await assertFails(setDoc(doc(alice(), `${base}/lesson:t10`), missing));
    });

    it('events are immutable and other users cannot create or read them', async () => {
      await seed((db) => setDoc(doc(db, `${base}/lesson:l1`), evidence()));
      await assertFails(updateDoc(doc(alice(), `${base}/lesson:l1`), { topic: 'x' }));
      await assertFails(deleteDoc(doc(alice(), `${base}/lesson:l1`)));
      await assertFails(getDoc(doc(bob(), `${base}/lesson:l1`)));
      await assertFails(setDoc(doc(bob(), `${base}/lesson:l5`), evidence({ eventId: 'lesson:l5' })));
    });
  });

  // ────────────────────────────────────────────────────────────────────
  describe('copilot_learning_progress aggregate', () => {
    const p = 'users/alice/copilot_learning_progress/software_engineer';

    it('lesson progress is client-writable; XP mirrors are not', async () => {
      await assertSucceeds(
        setDoc(doc(alice(), p), { careerId: 'software_engineer', completedLessonIds: ['l1'], totalLessons: 10 })
      );
      await assertSucceeds(updateDoc(doc(alice(), p), { completedLessonIds: arrayUnion('l2') }));
      await assertFails(updateDoc(doc(alice(), p), { careerTotalXp: 5 }));
      await assertFails(updateDoc(doc(alice(), p), { completedCourseEventIds: arrayUnion('quiz:x:0') }));
      await assertFails(updateDoc(doc(alice(), p), { courseEvidenceIds: arrayUnion('quiz:x:0') }));
    });

    it('cannot create the aggregate with server-owned keys, cannot delete it', async () => {
      await assertFails(setDoc(doc(alice(), p), { careerId: 'software_engineer', careerTotalXp: 999 }));
      await seed((db) => setDoc(doc(db, p), { careerId: 'software_engineer' }));
      await assertFails(deleteDoc(doc(alice(), p)));
    });

    it('client-writable fields are type and size validated', async () => {
      const ok = { careerId: 'software_engineer', completedLessonIds: ['l1'], totalLessons: 10 };
      await assertSucceeds(setDoc(doc(alice(), p), { ...ok, currentLevelTitle: null, totalLessons: null }));
      await assertFails(setDoc(doc(alice(), p), { ...ok, totalLessons: -1 }));
      await assertFails(setDoc(doc(alice(), p), { ...ok, totalLessons: 'ten' }));
      await assertFails(setDoc(doc(alice(), p), { ...ok, currentLevelTitle: 't'.repeat(301) }));
      await assertFails(setDoc(doc(alice(), p), { ...ok, completedLessonIds: 'l1' }));
      await assertFails(
        setDoc(doc(alice(), p), {
          ...ok,
          completedLessonIds: Array.from({ length: 5001 }, (_, i) => `l${i}`),
        })
      );
      await assertFails(setDoc(doc(alice(), p), { ...ok, ...manyFields(45) }));
    });

    it("another user cannot read or write alice's aggregate", async () => {
      await seed((db) => setDoc(doc(db, p), { careerId: 'software_engineer' }));
      await assertFails(getDoc(doc(bob(), p)));
      await assertFails(updateDoc(doc(bob(), p), { totalLessons: 5 }));
    });
  });

  // ────────────────────────────────────────────────────────────────────
  describe('copilot_daily_goals', () => {
    const gp = (id = GOAL_ID) => `users/alice/copilot_daily_goals/${id}`;

    it('owner can create valid daily, weekly, monthly and AI-style goals', async () => {
      await assertSucceeds(setDoc(doc(alice(), gp()), goal()));
      await assertSucceeds(
        setDoc(
          doc(alice(), gp(gid('2026-11-16', 2))), // weekly goal: Monday date
          goal({ date: '2026-11-16', xpReward: 150 })
        )
      );
      await assertSucceeds(
        setDoc(
          doc(alice(), gp(gid('2026-11', 0, 'software_engineer_gen_mo_01'))), // monthly goal
          goal({ date: '2026-11', xpReward: 400 })
        )
      );
      await assertSucceeds(
        setDoc(doc(alice(), gp(`alice_${TODAY}_1`)), goal({ id: `alice_${TODAY}_1` }))
      );
    });

    it('create is rejected for bad completion, XP, uid, date, id or index', async () => {
      await assertFails(setDoc(doc(alice(), gp()), goal({ isCompleted: true })));
      await assertFails(setDoc(doc(alice(), gp()), goal({ xpReward: 501 })));
      await assertFails(setDoc(doc(alice(), gp()), goal({ xpReward: -1 })));
      await assertFails(setDoc(doc(alice(), gp()), goal({ uid: 'bob' })));
      await assertFails(setDoc(doc(alice(), gp()), goal({ date: '19-11-2026' })));
      await assertFails(setDoc(doc(alice(), gp()), goal({ date: '2026-11-20' }))); // id date mismatch
      await assertFails(setDoc(doc(alice(), gp(gid(TODAY, 4))), goal()));
      await assertFails(setDoc(doc(alice(), gp(`bad id_${TODAY}_0`)), goal()));
      const noDate = goal();
      delete noDate.date;
      await assertFails(setDoc(doc(alice(), gp()), noDate));
      await assertFails(setDoc(doc(alice(), gp()), goal({ title: '' })));
      await assertFails(setDoc(doc(alice(), gp()), goal({ title: 't'.repeat(301) })));
      await assertFails(setDoc(doc(alice(), gp()), goal({ linkedSkill: 's'.repeat(101) })));
      await assertFails(setDoc(doc(alice(), gp()), goal(manyFields(35))));
    });

    it('a client cannot pre-set completedAt on create', async () => {
      await assertFails(setDoc(doc(alice(), gp()), goal({ completedAt: '2026-11-19T06:00:00.000Z' })));
    });

    it('impossible calendar dates are rejected (real calendar check)', async () => {
      const bad = [
        '2026-13-01',
        '2026-00-10',
        '2026-11-00',
        '2026-02-30',
        '2026-04-31',
        '2026-11-31',
        '2025-02-29', // not a leap year
        '2100-01-01', // outside 2000-2099
        '1999-12-31',
      ];
      for (const date of bad) {
        await assertFails(setDoc(doc(alice(), gp(gid(date))), goal({ date })));
      }
    });

    it('real calendar dates are accepted, including leap day and month ends', async () => {
      const good = ['2026-12-31', '2026-11-30', '2026-02-28', '2028-02-29', '2000-02-29', '2026-01-01'];
      for (const date of good) {
        await assertSucceeds(setDoc(doc(alice(), gp(gid(date))), goal({ date })));
      }
    });

    it('monthly goal dates must be a real yyyy-MM', async () => {
      for (const date of ['2026-13', '2026-00', '26-11', '2026-1']) {
        await assertFails(setDoc(doc(alice(), gp(gid(date))), goal({ date })));
      }
      await assertSucceeds(setDoc(doc(alice(), gp(gid('2026-12'))), goal({ date: '2026-12' })));
    });

    it("another user cannot create, read or delete alice's goals", async () => {
      await seed((db) => setDoc(doc(db, gp()), goal()));
      await assertFails(setDoc(doc(bob(), gp(gid(TODAY, 1, 'software_engineer_se_f_02'))), goal()));
      await assertFails(getDoc(doc(bob(), gp())));
      await assertFails(deleteDoc(doc(bob(), gp())));
    });

    it('owner can update goal text and a capped xpReward', async () => {
      await seed((db) => setDoc(doc(db, gp()), goal()));
      await assertSucceeds(updateDoc(doc(alice(), gp()), { title: 'New title' }));
      await assertSucceeds(updateDoc(doc(alice(), gp()), { xpReward: 20 }));
      await assertFails(updateDoc(doc(alice(), gp()), { xpReward: 501 }));
    });

    it('client can never complete a goal (false -> true)', async () => {
      await seed((db) => setDoc(doc(db, gp()), goal()));
      await assertFails(updateDoc(doc(alice(), gp()), { isCompleted: true }));
      await assertFails(updateDoc(doc(alice(), gp()), { isCompleted: true, completedAt: 'x' }));
    });

    it('client can un-complete a gateway-completed goal (true -> false) but cannot touch completedAt', async () => {
      await seed((db) =>
        setDoc(doc(db, gp()), goal({ isCompleted: true, completedAt: '2026-11-19T06:00:00.000Z' }))
      );
      await assertFails(updateDoc(doc(alice(), gp()), { completedAt: '2030-01-01T00:00:00.000Z' }));
      await assertFails(updateDoc(doc(alice(), gp()), { completedAt: deleteField() }));
      await assertSucceeds(updateDoc(doc(alice(), gp()), { isCompleted: false }));
    });

    it('uid, careerId and date are immutable once present', async () => {
      await seed((db) => setDoc(doc(db, gp()), goal()));
      await assertFails(updateDoc(doc(alice(), gp()), { date: '2026-11-20' }));
      await assertFails(updateDoc(doc(alice(), gp()), { careerId: 'ai_engineer' }));
      await assertFails(updateDoc(doc(alice(), gp()), { uid: 'bob' }));
      await assertFails(updateDoc(doc(alice(), gp()), { careerId: deleteField() }));
    });

    it('legacy goal without careerId can be upgraded by adding it', async () => {
      const legacy = goal();
      delete legacy.careerId;
      await seed((db) => setDoc(doc(db, gp()), legacy));
      await assertSucceeds(updateDoc(doc(alice(), gp()), { careerId: 'software_engineer' }));
    });

    it('owner can delete a goal', async () => {
      await seed((db) => setDoc(doc(db, gp()), goal()));
      await assertSucceeds(deleteDoc(doc(alice(), gp())));
    });
  });

  // ────────────────────────────────────────────────────────────────────
  describe('wildcard user subcollections', () => {
    it('client-writable subcollections stay owner read/write', async () => {
      await assertSucceeds(setDoc(doc(alice(), 'users/alice/copilot_progress/p1'), { xpEarned: 10 }));
      await assertSucceeds(getDoc(doc(alice(), 'users/alice/copilot_progress/p1')));
      await assertSucceeds(setDoc(doc(alice(), 'users/alice/copilot/skill_profile'), { targetRole: 'x' }));
      await assertSucceeds(setDoc(doc(alice(), 'users/alice/copilot_skill_gaps/g1'), { priority: 1 }));
      await assertSucceeds(setDoc(doc(alice(), 'users/alice/copilot_next_actions/a1'), { priority: 1 }));
      await assertSucceeds(setDoc(doc(alice(), 'users/alice/copilot_recommendations/r1'), { priority: 1 }));
      await assertSucceeds(setDoc(doc(alice(), 'users/alice/copilot_skill_gap_history/h1'), { gaps: [] }));
    });

    it('other users cannot read or write them', async () => {
      await seed((db) => setDoc(doc(db, 'users/alice/copilot_progress/p1'), { xpEarned: 10 }));
      await assertFails(getDoc(doc(bob(), 'users/alice/copilot_progress/p1')));
      await assertFails(setDoc(doc(bob(), 'users/alice/copilot_progress/p2'), { xpEarned: 10 }));
      await assertFails(getDoc(doc(anon(), 'users/alice/copilot_progress/p1')));
    });

    it('protected subcollections cannot be reopened through the catch-all, including nested paths', async () => {
      await assertFails(setDoc(doc(alice(), 'users/alice/copilot_goal_events/x'), { a: 1 }));
      await assertFails(setDoc(doc(alice(), 'users/alice/copilot_goal_template_events/x'), { a: 1 }));
      await assertFails(setDoc(doc(alice(), 'users/alice/copilot_daily_goals/g1/sub/doc'), { a: 1 }));
      await assertFails(
        setDoc(doc(alice(), 'users/alice/copilot_goal_template_events/x/sub/doc'), { a: 1 })
      );
      await assertFails(
        updateDoc(doc(alice(), 'users/alice/copilot_learning_progress/c/events/e'), { xp: 100 })
      );
      await assertFails(
        setDoc(doc(alice(), 'users/alice/copilot_learning_progress/c/other/doc'), { xp: 100 })
      );
    });

    it('documents current behaviour: an unknown owner subcollection is client-writable', async () => {
      // If a NEW server-written subcollection is added, it must be added to
      // serverOnlyUserSubs() in firestore.rules; this test documents why.
      await assertSucceeds(setDoc(doc(alice(), 'users/alice/some_new_collection/x'), { a: 1 }));
    });
  });

  // ────────────────────────────────────────────────────────────────────
  describe('server-only collections', () => {
    for (const col of ['rewards', 'quests', 'achievements', 'analytics']) {
      it(`${col}/{uid}: owner can read, nobody can write`, async () => {
        await seed((db) => setDoc(doc(db, `${col}/alice`), { v: 1 }));
        await assertSucceeds(getDoc(doc(alice(), `${col}/alice`)));
        await assertFails(getDoc(doc(bob(), `${col}/alice`)));
        await assertFails(setDoc(doc(alice(), `${col}/alice`), { v: 2 }));
        await assertFails(updateDoc(doc(alice(), `${col}/alice`), { v: 3 }));
        await assertFails(deleteDoc(doc(alice(), `${col}/alice`)));
        await assertFails(setDoc(doc(alice(), `${col}/new`), { v: 1 }));
      });
    }

    it('rewards history is read-only for the owner', async () => {
      await seed((db) => setDoc(doc(db, 'rewards/alice/history/h1'), { xpAmount: 20 }));
      await assertSucceeds(getDoc(doc(alice(), 'rewards/alice/history/h1')));
      await assertFails(getDoc(doc(bob(), 'rewards/alice/history/h1')));
      await assertFails(setDoc(doc(alice(), 'rewards/alice/history/h2'), { xpAmount: 9999 }));
      await assertFails(deleteDoc(doc(alice(), 'rewards/alice/history/h1')));
    });

    it('rewards/quests/achievements cannot be created by a client even for itself', async () => {
      await assertFails(setDoc(doc(alice(), 'rewards/alice'), { streakShieldCount: 99 }));
      await assertFails(setDoc(doc(alice(), 'quests/alice'), { claimedQuestIds: [] }));
      await assertFails(setDoc(doc(alice(), 'achievements/alice'), { unlocked: [] }));
    });
  });

  // ────────────────────────────────────────────────────────────────────
  describe('leaderboard', () => {
    const p = 'leaderboard/global/entries/alice';

    it('any signed-in user can read; anonymous cannot', async () => {
      await seed((db) => setDoc(doc(db, p), { totalXp: 100 }));
      await assertSucceeds(getDoc(doc(alice(), p)));
      await assertSucceeds(getDoc(doc(bob(), p)));
      await assertFails(getDoc(doc(anon(), p)));
    });

    it('nobody can create or update; only the owner can delete', async () => {
      await seed((db) => setDoc(doc(db, p), { totalXp: 100 }));
      await assertFails(updateDoc(doc(alice(), p), { totalXp: 999999 }));
      await assertFails(setDoc(doc(bob(), 'leaderboard/global/entries/bob'), { totalXp: 999999 }));
      await assertFails(deleteDoc(doc(bob(), p)));
      await assertSucceeds(deleteDoc(doc(alice(), p)));
    });

    it('weekly boards follow the same rules', async () => {
      const w = 'leaderboard/weekly_2026_11_16/entries/alice';
      await seed((db) => setDoc(doc(db, w), { weeklyXp: 10 }));
      await assertSucceeds(getDoc(doc(bob(), w)));
      await assertFails(setDoc(doc(alice(), w), { weeklyXp: 99999 }));
    });
  });

  // ────────────────────────────────────────────────────────────────────
  describe('ai_memory', () => {
    it('owner read/write, others denied', async () => {
      await assertSucceeds(setDoc(doc(alice(), 'ai_memory/alice'), { xp: 1 }));
      await assertSucceeds(setDoc(doc(alice(), 'ai_memory/alice/careers/software_engineer'), { xp: 1 }));
      await assertSucceeds(deleteDoc(doc(alice(), 'ai_memory/alice')));
      await assertFails(getDoc(doc(bob(), 'ai_memory/alice')));
      await assertFails(setDoc(doc(bob(), 'ai_memory/alice'), { xp: 1 }));
    });

    it('documents are limited to 80 fields (root and nested)', async () => {
      await assertFails(setDoc(doc(alice(), 'ai_memory/alice'), manyFields(90)));
      await assertFails(setDoc(doc(alice(), 'ai_memory/alice/careers/software_engineer'), manyFields(90)));
    });
  });

  // ────────────────────────────────────────────────────────────────────
  for (const col of ['saved_jobs', 'applications']) {
    describe(col, () => {
      const data = (uid, over = {}) => ({ userId: uid, jobTitle: 'Engineer', companyName: 'Acme', ...over });

      it('owner can create with the uid_ prefix', async () => {
        await assertSucceeds(setDoc(doc(alice(), `${col}/alice_job1`), data('alice')));
      });

      it('document-id squatting is rejected', async () => {
        await assertFails(setDoc(doc(bob(), `${col}/alice_job1`), data('bob')));
        await assertFails(setDoc(doc(bob(), `${col}/alice_job1`), data('alice')));
        // the victim is not blocked
        await assertSucceeds(setDoc(doc(alice(), `${col}/alice_job1`), data('alice')));
      });

      it('ids without the caller prefix are rejected, even with the right userId', async () => {
        await assertFails(setDoc(doc(alice(), `${col}/job1`), data('alice')));
        await assertFails(setDoc(doc(alice(), `${col}/alice_`), data('alice')));
        await assertFails(setDoc(doc(alice(), `${col}/alicex_job1`), data('alice')));
      });

      it('userId must be the caller', async () => {
        await assertFails(setDoc(doc(alice(), `${col}/alice_job2`), data('bob')));
      });

      it('existence probe: own prefix allowed, foreign prefix denied', async () => {
        await assertSucceeds(getDoc(doc(alice(), `${col}/alice_missing`)));
        await assertFails(getDoc(doc(alice(), `${col}/bob_missing`)));
      });

      it('owner can read, update and delete; others cannot', async () => {
        await seed((db) => setDoc(doc(db, `${col}/alice_job1`), data('alice')));
        await assertSucceeds(getDoc(doc(alice(), `${col}/alice_job1`)));
        await assertFails(getDoc(doc(bob(), `${col}/alice_job1`)));
        await assertSucceeds(updateDoc(doc(alice(), `${col}/alice_job1`), { jobTitle: 'Senior' }));
        await assertFails(updateDoc(doc(alice(), `${col}/alice_job1`), { userId: 'bob' }));
        await assertFails(updateDoc(doc(bob(), `${col}/alice_job1`), { jobTitle: 'x' }));
        await assertFails(deleteDoc(doc(bob(), `${col}/alice_job1`)));
        await assertSucceeds(deleteDoc(doc(alice(), `${col}/alice_job1`)));
      });

      it('list is only allowed when constrained to the caller', async () => {
        await seed(async (db) => {
          await setDoc(doc(db, `${col}/alice_job1`), data('alice'));
          await setDoc(doc(db, `${col}/bob_job1`), data('bob'));
        });
        await assertSucceeds(getDocs(query(collection(alice(), col), where('userId', '==', 'alice'))));
        await assertFails(getDocs(collection(alice(), col)));
        await assertFails(getDocs(query(collection(alice(), col), where('userId', '==', 'bob'))));
      });

      it('documents are limited to 60 fields', async () => {
        await assertFails(setDoc(doc(alice(), `${col}/alice_wide`), data('alice', manyFields(61))));
      });
    });
  }

  describe('applications cover letter size', () => {
    it('create and update are limited to 10000 characters', async () => {
      const ok = { userId: 'alice', coverLetter: 'x'.repeat(10000) };
      await assertSucceeds(setDoc(doc(alice(), 'applications/alice_job1'), ok));
      await assertFails(
        setDoc(doc(alice(), 'applications/alice_job2'), { userId: 'alice', coverLetter: 'x'.repeat(10001) })
      );
      await assertFails(updateDoc(doc(alice(), 'applications/alice_job1'), { coverLetter: 'x'.repeat(10001) }));
    });
  });

  // ────────────────────────────────────────────────────────────────────
  describe('default deny', () => {
    it('unknown top-level collections are denied for everyone', async () => {
      await seed((db) => setDoc(doc(db, 'random/doc'), { a: 1 }));
      await assertFails(getDoc(doc(alice(), 'random/doc')));
      await assertFails(setDoc(doc(alice(), 'random/doc2'), { a: 1 }));
      await assertFails(getDoc(doc(anon(), 'random/doc')));
    });
  });
});

/*
README — how to run (from the repository root; needs Node 18+, Java 11+ and firebase-tools)

  cd test/firestore_rules && npm install && cd ../..
  firebase emulators:exec --config test/firestore_rules/firebase.test.json \
    --project demo-career-guide --only firestore \
    "node --test test/firestore_rules/firestore.rules.test.js"

Expected result when the rules are correct: every test reports "ok", the summary
shows "fail 0", and the command exits with code 0. If firestore.rules has a
syntax error the emulator reports it while loading the rules and every test fails.
*/