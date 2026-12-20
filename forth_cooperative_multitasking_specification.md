# Forth Cooperative Multitasking Specification

This document defines a lightweight, priority-based cooperative multitasking system for a custom Forth Virtual Machine (C / Assembly). It is structured as an implementation guide for a coding agent.

---

## 1. Architecture Overview

- **Scheduling Model:** Cooperative, priority-ordered round-robin with time-based delays and semaphore gating.
- **Task List:** A singly linked list sorted in ascending order of `priority` (**lower value = higher priority**).
- **Power Management:** When no tasks are ready to run, the scheduler calculates the shortest remaining wait time and puts the host system/MCU to sleep (`sleep()`).
- **Context Switching:** Triggered explicitly by tasks calling `ms` or `pause`. Only `IP`, `RSP`, `DSP`, and `TOS` (cached top-of-stack) are switched.

### Global Scheduler State

| Variable | Type | Description |
| :--- | :--- | :--- |
| `first_task` | `cell *` | Pointer to the head of the priority-sorted task list (highest priority task). |
| `task` | `cell *` | Pointer to the currently executing Task Control Block (TCB). |

---

## 2. Task Control Block (TCB) Memory Layout

Each task is allocated in the Forth dictionary (e.g., in the data field area of a task dictionary entry). Total size is **54 cells**.

### TCB Field Table

| Cell Offset | Field Name | Size (Cells) | Description / Behavior |
| :---: | :--- | :---: | :--- |
| `+0` | `wake_at` | 1 | Target system timestamp (in ms). Task is time-eligible if `ms? >= wake_at`. |
| `+1` | `*semaphore` | 1 | Pointer to a semaphore cell. `0` = no semaphore (always ready). Non-zero = task runs only if `*semaphore != 0`. |
| `+2` | `*next_task` | 1 | Pointer to the next TCB in the sorted list. `0` indicates the end of the list. |
| `+3` | `priority` | 1 | Task priority. **Lower numerical value = higher priority.** |
| `+4` | `DSP` | 1 | Saved Data Stack Pointer for this task. |
| `+5` | `RSP` | 1 | Saved Return Stack Pointer for this task. |
| `+6` | `DS_bottom` | 32 | Private Data Stack buffer (offsets `+6` through `+37`). |
| `+38` | `RS_bottom` | 16 | Private Return Stack buffer (offsets `+38` through `+53`). |

### ASCII Memory Map (TCB)

```text
Offset (Cells)
      +---------------------------------------------------+
  +0  | wake_at      (1 cell)  : Target wake timestamp    |
      +---------------------------------------------------+
  +1  | *semaphore   (1 cell)  : 0 or ptr to flag cell    |
      +---------------------------------------------------+
  +2  | *next_task   (1 cell)  : Ptr to next TCB (or 0)   |
      +---------------------------------------------------+
  +3  | priority     (1 cell)  : Lower = higher priority  |
      +---------------------------------------------------+
  +4  | DSP          (1 cell)  : Saved Data Stack Ptr     |
      +---------------------------------------------------+
  +5  | RSP          (1 cell)  : Saved Return Stack Ptr   |
      +---------------------------------------------------+
  +6  |                                                   |
  ..  | DS_bottom    (32 cells): Private Data Stack       |
 +37  |                                                   |
      +---------------------------------------------------+
 +38  |                                                   |
  ..  | RS_bottom    (16 cells): Private Return Stack     |
 +53  |                                                   |
      +---------------------------------------------------+
```

### Priority-Sorted Task List Structure

```text
first_task
    |
    v
+---------------+      +---------------+      +---------------+
| Task A        |      | Task B        |      | Task C        |
| priority: 1   |      | priority: 5   |      | priority: 10  |
| next_task ----+----->| next_task ----+----->| next_task: 0  |
+---------------+      +---------------+      +---------------+
 (Highest Prio)                                 (Lowest Prio)
```

---

## 3. Core Forth Words

| Word | Stack Effect | Description |
| :--- | :--- | :--- |
| `ms` | `( n -- )` | Suspends the current task for `n` milliseconds, saves its context, and runs the scheduler to switch to the highest-priority ready task. |
| `pause` | `( -- )` | Yields execution immediately. Defined simply as `: pause 0 ms ;`. |
| `create_task` | `( xt -- task_addr )` | Allocates and initializes a 54-cell TCB for the execution token `xt`. Leaves the TCB address on the stack. |
| `add_task` | `( task_addr -- )` | Inserts the TCB at `task_addr` into the `first_task` linked list, maintaining ascending `priority` order. |

---

## 4. Scheduler & Context Switch (`ms`)

### Scheduler Flowchart

```text
                    [ Enter: ms ( n -- ) ]
                              |
                              v
               +-----------------------------+
               | task->wake_at = ms?() + n   |
               | Save Context:               |
               |   PUSHR IP                  |
               |   task->RSP = RSP           |
               |   task->DSP = DSP + 1 (*)   |
               +-----------------------------+
                              |
                              v
          +------> [ start_from_first_task ]
          |                   |
          |                   v
          |    +-----------------------------+
          |    | now = ms?()                 |
          |    | task = first_task           |
          |    | first_wake_at = task->wake  |
          |    +-----------------------------+
          |                   |
          |                   v
          |    +---> [ loop_thru_tasks ]
          |    |              |
          |    |              v
          |    |     /-----------------\   No
          |    |    <  now >= wake_at?  >------+
          |    |     \-----------------/       |
          |    |              | Yes            |
          |    |              v                |
          |    |     /-----------------\   No  |
          |    |    <  sem == 0 OR      >------+
          |    |    <  *sem != 0 ?      >      |
          |    |     \-----------------/       |
          |    |              | Yes            |
          |    |              v                v
          |    |      [ load_context ]    [ next_task ]
          |    |              |                |
          |    |              v                v
          |    |   +-------------------+  +---------------------------+
          |    |   | DSP = task->DSP   |  | if (wake_at < first_wake) |
          |    |   | POP TOS           |  |   first_wake = wake_at    |
          |    |   | RSP = task->RSP   |  +---------------------------+
          |    |   | POPR IP           |               |
          |    |   | NEXT              |               v
          |    |   +-------------------+     /-------------------\
          |    |                            < task->next_task == 0 >
          |    |                             \-------------------/
          |    |                               | Yes          | No
          |    |                               v              v
          |    |                    +--------------------+  +----------------------+
          +----|--------------------| sleep(first_wake   |  | task = task->next    |
               |                    |       - now)       |  +----------------------+
               |                    +--------------------+             |
               +-------------------------------------------------------+

(*) Note: TOS holds `n`, which is consumed by `ms`. Do not push TOS onto the
    Data Stack; adjust DSP by 1 cell to discard the consumed parameter.
```

### Reference Pseudocode: `ms ( n -- )`

```c
// Prerequisite: TOS holds `n` (delay in ms)
void word_ms(void) {
    // 1. Set wake-up timestamp for current task
    task->wake_at = get_ms() + TOS;

    // 2. Save current task context
    // TOS is consumed by `ms`, so it is NOT pushed to DS.
    PUSHR(IP);
    task->RSP = (cell *)RSP;
    task->DSP = (cell *)DSP + 1; // Adjust according to stack growth direction

    // 3. Scheduler loop
start_from_the_first_task:
    cell now = get_ms();
    task = first_task;
    cell first_wake_at = task->wake_at;

loop_thru_tasks:
    // Check time eligibility
    if (now >= task->wake_at) {
        // Check semaphore eligibility
        if (task->semaphore == 0 || *(task->semaphore) != 0) {
            goto load_context;
        }
    }

next_task:
    // Track earliest upcoming wake-up time
    if (task->wake_at < first_wake_at) {
        first_wake_at = task->wake_at;
    }

    // End of list reached: no tasks are ready -> sleep MCU/VM
    if (task->next_task == 0) {
        sleep(first_wake_at - now);
        goto start_from_the_first_task;
    } else {
        task = task->next_task;
        goto loop_thru_tasks;
    }

    // 4. Restore selected task context
load_context:
    DSP = task->DSP;
    POP(TOS);

    RSP = task->RSP;
    POPR(IP);

    NEXT();
}
```

---

## 5. Task Insertion (`add_task`)

Inserts a newly created TCB into the `first_task` singly linked list sorted by `priority` (lowest value first).

### Reference Pseudocode: `add_task ( task_addr -- )`

```c
void word_add_task(void) {
    cell *new_task = (cell *)POP();

    // Case 1: List is empty OR new_task has higher/equal priority than head
    if (first_task == 0 || new_task->priority <= first_task->priority) {
        new_task->next_task = first_task;
        first_task = new_task;
    } else {
        // Case 2: Traverse list to find insertion point
        cell *t = first_task;
        while ((t->next_task != 0) && (t->next_task->priority < new_task->priority)) {
            t = t->next_task;
        }
        new_task->next_task = t->next_task;
        t->next_task = new_task;
    }

    NEXT();
}
```

---

## 6. Implementation Notes for the Coding Agent

1. **Stack Growth Direction:** The pseudocode `task->DSP = (cell *)DSP + 1` assumes a downward-growing stack (or a specific VM pointer convention) where popping `TOS` increments `DSP`. Verify your Forth VM's stack direction and `TOS` caching behavior when saving/restoring `DSP` and `RSP`.
2. **Initial Context in `create_task ( xt -- task_addr )`:**
   - Initialize `wake_at = 0`, `*semaphore = 0`, `*next_task = 0`, and a default `priority`.
   - Set up the initial `RSP` and `DSP` pointing into `RS_bottom` and `DS_bottom`.
   - Pre-populate the task's Return Stack with the entry point `xt` (or a trampoline word) so that the first `POPR IP` followed by `NEXT` starts executing `xt`.
   - Ensure the initial Data Stack has a dummy cell ready for `POP TOS` during the first `load_context`.
3. **Timer Wrap-around (Optional Hardening):** If `ms?` returns a 32-bit unsigned millisecond counter, consider using signed difference comparison `(int32_t)(now - task->wake_at) >= 0` instead of `now >= task->wake_at` to safely handle counter overflow.
4. **Sleep Guard:** Before calling `sleep(first_wake_at - now)`, ensure `first_wake_at > now` (e.g., in case a task was blocked only on a semaphore while its `wake_at` was in the past) to avoid passing a negative or huge unsigned value to `sleep()`.