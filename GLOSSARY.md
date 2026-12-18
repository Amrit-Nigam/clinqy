# Clinqy

Clinqy carries out requests in a person's apps and browser while keeping the target, permission to act, and observed result distinct.

## Language

**Task**:
A user's requested piece of work, including the outcomes still owed to that user.
_Avoid_: Click sequence, model turn

**Run**:
An execution of a **Task**, from its start until it stops or reaches a reported result.
_Avoid_: Task definition, model conversation

**Input delivery**:
The dispatch of an interaction to its intended target, distinct from evidence that the desired result happened.
_Avoid_: Success, task completion

**Confirmed effect**:
An observed result that supports the effect claimed for an interaction.
_Avoid_: Input delivered, screen changed

**Uncertain effect**:
An interaction whose delivery or resulting effect is unresolved.
_Avoid_: Safe to retry, definitely failed

**Outcome requirement**:
A result that is still owed before a **Task** may be reported complete.
_Avoid_: Planned click, attempted step

**Observation**:
A bounded view of a particular app, window, or browser document at a particular moment.
_Avoid_: Continuous awareness, current screen without a target

**Owned tab**:
A browser tab assigned to a particular **Run**, whether created for that work or explicitly adopted.
_Avoid_: Active tab, any open tab

**Adopted tab**:
An existing user tab temporarily assigned as an **Owned tab** for a **Run**.
_Avoid_: Newly created task tab

**Browser job**:
A **Run** with its own browser target and execution state.
_Avoid_: Delegated worker, extra desktop operator

**Delegated worker**:
A bounded research, analysis, or drafting assignment whose result returns to the lead **Run**.
_Avoid_: Browser job, independent authority to act
