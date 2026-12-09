## 1.1.6
* feat: When the recorder stops by itself, the state stream sends an error first, then the `stop` state. Its code is the reason (`config_change_restart_failed`, `media_services_reset`, `interruption_ended_without_resume`, `interruption_resume_failed`); message and details carry the underlying error (`<domain> <code> '<fourCC>'`) when there is one. Only the dual-output recorder (`startStreamDual`) reports it.

## 1.1.5
* fix: `stopDual` fails the M4A when its writer drops more than 5 s of audio, stops encoding it, and reports `m4aDroppedMs`.
* fix: `stopDual` reports a failed writer's error; a path is only returned when its writer succeeded.
* fix: `cancel` deletes both files of a dual recording.

## 1.1.4
* fix: Wrong deprecation on allowBluetooth on XCode 26.0.

## 1.1.3
* fix: Recording should resume after pause when in background.

## 1.1.2
* fix: Audio interruption with incoming call.

## 1.1.1
* fix: Calling stop never ends when not recording.

## 1.1.0
* feat: Add AudioInterruptionMode to `RecordConfig`.
* feat: Add stream buffer size option.
* feat: Allow background recording.

## 1.0.0
* chore: Support Swift Package Manager.
* chore: Set SDK version to >= 12.0.
* fix: Properly dispose recorder on app termination.