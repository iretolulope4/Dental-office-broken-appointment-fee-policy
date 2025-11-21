;; Broken Appointment Manager Contract
;; Tracks missed appointments, implements fee policies, processes charges, sends reminders, and reduces practice revenue loss

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-invalid-status (err u103))
(define-constant err-already-processed (err u104))
(define-constant err-invalid-amount (err u105))
(define-constant err-invalid-timestamp (err u106))
(define-constant err-payment-failed (err u107))

;; Appointment status constants
(define-constant status-scheduled u1)
(define-constant status-completed u2)
(define-constant status-cancelled u3)
(define-constant status-no-show u4)

;; Fee tier constants (in hours)
(define-constant tier-24h u24)
(define-constant tier-48h u48)
(define-constant tier-72h u72)

;; Data Variables
(define-data-var appointment-nonce uint u0)
(define-data-var fee-24h uint u5000000) ;; 5 STX
(define-data-var fee-48h uint u2500000) ;; 2.5 STX
(define-data-var fee-72h uint u0) ;; Free cancellation
(define-data-var no-show-fee uint u10000000) ;; 10 STX
(define-data-var cancellation-window uint u72) ;; 72 hours minimum notice
(define-data-var total-revenue-loss uint u0)

;; Data Maps
(define-map appointments
  { appointment-id: uint }
  {
    patient: principal,
    scheduled-time: uint,
    appointment-type: (string-ascii 50),
    deposit: uint,
    status: uint,
    created-at: uint,
    cancelled-at: (optional uint),
    fee-charged: uint,
    fee-paid: bool,
    reminder-sent: bool
  }
)

(define-map patient-stats
  { patient: principal }
  {
    total-scheduled: uint,
    total-completed: uint,
    total-cancelled: uint,
    total-no-shows: uint,
    total-fees-assessed: uint,
    total-fees-paid: uint,
    compliance-score: uint
  }
)

(define-map practice-staff
  { staff: principal }
  { authorized: bool }
)

(define-map fee-waivers
  { appointment-id: uint }
  {
    waived-by: principal,
    reason: (string-ascii 200),
    waived-at: uint
  }
)

;; Authorization Functions
(define-private (is-authorized (caller principal))
  (or 
    (is-eq caller contract-owner)
    (default-to false (get authorized (map-get? practice-staff { staff: caller })))
  )
)

;; Administrative Functions
(define-public (add-staff (staff principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set practice-staff { staff: staff } { authorized: true }))
  )
)

(define-public (remove-staff (staff principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set practice-staff { staff: staff } { authorized: false }))
  )
)

(define-public (update-fee-policy (fee-24 uint) (fee-48 uint) (fee-72 uint) (no-show uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (var-set fee-24h fee-24)
    (var-set fee-48h fee-48)
    (var-set fee-72h fee-72)
    (var-set no-show-fee no-show)
    (ok true)
  )
)

(define-public (set-cancellation-window (hours uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (var-set cancellation-window hours)
    (ok true)
  )
)

;; Appointment Management Functions
(define-public (register-appointment (patient principal) (scheduled-time uint) (appointment-type (string-ascii 50)) (deposit uint))
  (let
    (
      (appointment-id (+ (var-get appointment-nonce) u1))
      (current-time block-height)
    )
    (asserts! (is-authorized tx-sender) err-unauthorized)
    (asserts! (> scheduled-time current-time) err-invalid-timestamp)
    
    ;; Create appointment record
    (map-set appointments
      { appointment-id: appointment-id }
      {
        patient: patient,
        scheduled-time: scheduled-time,
        appointment-type: appointment-type,
        deposit: deposit,
        status: status-scheduled,
        created-at: current-time,
        cancelled-at: none,
        fee-charged: u0,
        fee-paid: false,
        reminder-sent: false
      }
    )
    
    ;; Update patient stats
    (update-patient-stats-scheduled patient)
    
    ;; Increment nonce
    (var-set appointment-nonce appointment-id)
    (ok appointment-id)
  )
)

(define-public (cancel-appointment (appointment-id uint) (cancellation-time uint))
  (let
    (
      (appointment (unwrap! (map-get? appointments { appointment-id: appointment-id }) err-not-found))
      (hours-notice (calculate-hours-notice (get scheduled-time appointment) cancellation-time))
      (cancellation-fee (calculate-cancellation-fee hours-notice))
    )
    (asserts! (is-authorized tx-sender) err-unauthorized)
    (asserts! (is-eq (get status appointment) status-scheduled) err-invalid-status)
    
    ;; Update appointment with cancellation
    (map-set appointments
      { appointment-id: appointment-id }
      (merge appointment {
        status: status-cancelled,
        cancelled-at: (some cancellation-time),
        fee-charged: cancellation-fee
      })
    )
    
    ;; Update patient stats
    (update-patient-stats-cancelled (get patient appointment) cancellation-fee)
    
    ;; Track revenue impact
    (var-set total-revenue-loss (+ (var-get total-revenue-loss) cancellation-fee))
    
    (ok { fee: cancellation-fee, hours-notice: hours-notice })
  )
)

(define-public (record-no-show (appointment-id uint))
  (let
    (
      (appointment (unwrap! (map-get? appointments { appointment-id: appointment-id }) err-not-found))
      (no-show-charge (var-get no-show-fee))
    )
    (asserts! (is-authorized tx-sender) err-unauthorized)
    (asserts! (is-eq (get status appointment) status-scheduled) err-invalid-status)
    
    ;; Update appointment as no-show
    (map-set appointments
      { appointment-id: appointment-id }
      (merge appointment {
        status: status-no-show,
        fee-charged: no-show-charge
      })
    )
    
    ;; Update patient stats
    (update-patient-stats-no-show (get patient appointment) no-show-charge)
    
    ;; Track revenue impact
    (var-set total-revenue-loss (+ (var-get total-revenue-loss) no-show-charge))
    
    (ok no-show-charge)
  )
)

(define-public (mark-completed (appointment-id uint))
  (let
    (
      (appointment (unwrap! (map-get? appointments { appointment-id: appointment-id }) err-not-found))
    )
    (asserts! (is-authorized tx-sender) err-unauthorized)
    (asserts! (is-eq (get status appointment) status-scheduled) err-invalid-status)
    
    ;; Update appointment as completed
    (map-set appointments
      { appointment-id: appointment-id }
      (merge appointment { status: status-completed })
    )
    
    ;; Update patient stats
    (update-patient-stats-completed (get patient appointment))
    
    (ok true)
  )
)

(define-public (mark-reminder-sent (appointment-id uint))
  (let
    (
      (appointment (unwrap! (map-get? appointments { appointment-id: appointment-id }) err-not-found))
    )
    (asserts! (is-authorized tx-sender) err-unauthorized)
    
    (ok (map-set appointments
      { appointment-id: appointment-id }
      (merge appointment { reminder-sent: true })
    ))
  )
)

;; Fee Management Functions
(define-public (process-fee-payment (appointment-id uint))
  (let
    (
      (appointment (unwrap! (map-get? appointments { appointment-id: appointment-id }) err-not-found))
      (fee-amount (get fee-charged appointment))
    )
    (asserts! (> fee-amount u0) err-invalid-amount)
    (asserts! (not (get fee-paid appointment)) err-already-processed)
    
    ;; Process payment from patient to contract
    (try! (stx-transfer? fee-amount (get patient appointment) (as-contract tx-sender)))
    
    ;; Update appointment
    (map-set appointments
      { appointment-id: appointment-id }
      (merge appointment { fee-paid: true })
    )
    
    ;; Update patient stats
    (update-patient-fee-paid (get patient appointment) fee-amount)
    
    (ok true)
  )
)

(define-public (waive-fee (appointment-id uint) (reason (string-ascii 200)))
  (let
    (
      (appointment (unwrap! (map-get? appointments { appointment-id: appointment-id }) err-not-found))
    )
    (asserts! (is-authorized tx-sender) err-unauthorized)
    (asserts! (> (get fee-charged appointment) u0) err-invalid-amount)
    
    ;; Record waiver
    (map-set fee-waivers
      { appointment-id: appointment-id }
      {
        waived-by: tx-sender,
        reason: reason,
        waived-at: block-height
      }
    )
    
    ;; Update appointment
    (map-set appointments
      { appointment-id: appointment-id }
      (merge appointment { 
        fee-charged: u0,
        fee-paid: true
      })
    )
    
    (ok true)
  )
)

;; Helper Functions
(define-private (calculate-hours-notice (scheduled-time uint) (cancellation-time uint))
  (if (>= scheduled-time cancellation-time)
    (/ (- scheduled-time cancellation-time) u1) ;; Simplified: treating blocks as hours
    u0
  )
)

(define-private (calculate-cancellation-fee (hours-notice uint))
  (if (>= hours-notice tier-72h)
    (var-get fee-72h)
    (if (>= hours-notice tier-48h)
      (var-get fee-48h)
      (var-get fee-24h)
    )
  )
)

(define-private (update-patient-stats-scheduled (patient principal))
  (let
    (
      (stats (default-to 
        { total-scheduled: u0, total-completed: u0, total-cancelled: u0, 
          total-no-shows: u0, total-fees-assessed: u0, total-fees-paid: u0, compliance-score: u100 }
        (map-get? patient-stats { patient: patient })
      ))
    )
    (map-set patient-stats
      { patient: patient }
      (merge stats { total-scheduled: (+ (get total-scheduled stats) u1) })
    )
  )
)

(define-private (update-patient-stats-completed (patient principal))
  (let
    (
      (stats (unwrap-panic (map-get? patient-stats { patient: patient })))
      (new-completed (+ (get total-completed stats) u1))
    )
    (map-set patient-stats
      { patient: patient }
      (merge stats { 
        total-completed: new-completed,
        compliance-score: (calculate-compliance-score 
          new-completed 
          (get total-cancelled stats) 
          (get total-no-shows stats)
          (get total-scheduled stats)
        )
      })
    )
  )
)

(define-private (update-patient-stats-cancelled (patient principal) (fee uint))
  (let
    (
      (stats (unwrap-panic (map-get? patient-stats { patient: patient })))
      (new-cancelled (+ (get total-cancelled stats) u1))
      (new-fees (+ (get total-fees-assessed stats) fee))
    )
    (map-set patient-stats
      { patient: patient }
      (merge stats { 
        total-cancelled: new-cancelled,
        total-fees-assessed: new-fees,
        compliance-score: (calculate-compliance-score 
          (get total-completed stats)
          new-cancelled
          (get total-no-shows stats)
          (get total-scheduled stats)
        )
      })
    )
  )
)

(define-private (update-patient-stats-no-show (patient principal) (fee uint))
  (let
    (
      (stats (unwrap-panic (map-get? patient-stats { patient: patient })))
      (new-no-shows (+ (get total-no-shows stats) u1))
      (new-fees (+ (get total-fees-assessed stats) fee))
    )
    (map-set patient-stats
      { patient: patient }
      (merge stats { 
        total-no-shows: new-no-shows,
        total-fees-assessed: new-fees,
        compliance-score: (calculate-compliance-score 
          (get total-completed stats)
          (get total-cancelled stats)
          new-no-shows
          (get total-scheduled stats)
        )
      })
    )
  )
)

(define-private (update-patient-fee-paid (patient principal) (amount uint))
  (let
    (
      (stats (unwrap-panic (map-get? patient-stats { patient: patient })))
    )
    (map-set patient-stats
      { patient: patient }
      (merge stats { total-fees-paid: (+ (get total-fees-paid stats) amount) })
    )
  )
)

(define-private (calculate-compliance-score (completed uint) (cancelled uint) (no-shows uint) (total uint))
  (if (is-eq total u0)
    u100
    (let
      (
        (negative-events (+ cancelled (* no-shows u2))) ;; No-shows count double
        (positive-events completed)
      )
      (if (is-eq total u0)
        u100
        (/ (* positive-events u100) total)
      )
    )
  )
)

;; Read-only Functions
(define-read-only (get-appointment (appointment-id uint))
  (map-get? appointments { appointment-id: appointment-id })
)

(define-read-only (get-patient-history (patient principal))
  (map-get? patient-stats { patient: patient })
)

(define-read-only (get-fee-schedule)
  {
    fee-24h: (var-get fee-24h),
    fee-48h: (var-get fee-48h),
    fee-72h: (var-get fee-72h),
    no-show-fee: (var-get no-show-fee),
    cancellation-window: (var-get cancellation-window)
  }
)

(define-read-only (calculate-compliance-score-for (patient principal))
  (match (map-get? patient-stats { patient: patient })
    stats (ok (get compliance-score stats))
    (ok u100)
  )
)

(define-read-only (get-total-revenue-loss)
  (var-get total-revenue-loss)
)

(define-read-only (get-fee-waiver (appointment-id uint))
  (map-get? fee-waivers { appointment-id: appointment-id })
)

(define-read-only (is-staff-authorized (staff principal))
  (default-to false (get authorized (map-get? practice-staff { staff: staff })))
)


;; title: broken-appointment-manager
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

