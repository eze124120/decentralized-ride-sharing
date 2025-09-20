;; Payment Escrow Smart Contract
;; Automated payment processing and dispute resolution for decentralized ride sharing

;; constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u200))
(define-constant err-not-found (err u201))
(define-constant err-already-exists (err u202))
(define-constant err-invalid-parameters (err u203))
(define-constant err-unauthorized (err u204))
(define-constant err-insufficient-funds (err u205))
(define-constant err-escrow-locked (err u206))
(define-constant err-escrow-expired (err u207))
(define-constant err-dispute-active (err u208))
(define-constant err-payment-released (err u209))
(define-constant min-escrow-amount u1000) ;; Minimum escrow in microSTX
(define-constant escrow-timeout-blocks u144) ;; ~24 hours timeout
(define-constant dispute-timeout-blocks u1008) ;; ~7 days dispute period
(define-constant platform-fee-basis-points u25) ;; 0.25% platform fee

;; data structures
(define-map escrow-accounts uint {
    ride-id: uint,
    passenger: principal,
    driver: principal,
    amount: uint,
    platform-fee: uint,
    status: (string-ascii 20), ;; "locked", "released", "refunded", "disputed"
    created-at: uint,
    timeout-at: uint,
    released-at: (optional uint),
    dispute-reason: (optional (string-ascii 200))
})

(define-map user-balances principal uint)
(define-map pending-withdrawals principal uint)
(define-map dispute-votes uint {voter: principal, vote-for-driver: bool, stake: uint})
(define-map dispute-details uint {
    total-votes: uint,
    driver-votes: uint,
    passenger-votes: uint,
    total-stake: uint,
    resolution-deadline: uint,
    resolved: bool
})

;; data vars
(define-data-var next-escrow-id uint u1)
(define-data-var total-escrowed uint u0)
(define-data-var total-disputes uint u0)
(define-data-var contract-paused bool false)
(define-data-var platform-treasury uint u0)

;; private functions
(define-private (calculate-platform-fee (amount uint))
    (/ (* amount platform-fee-basis-points) u10000))

(define-private (is-escrow-expired (escrow-data {ride-id: uint, passenger: principal, driver: principal, amount: uint, platform-fee: uint, status: (string-ascii 20), created-at: uint, timeout-at: uint, released-at: (optional uint), dispute-reason: (optional (string-ascii 200))}))
    (> stacks-block-height (get timeout-at escrow-data)))

(define-private (can-release-payment (escrow-id uint) (caller principal))
    (let ((escrow-data (unwrap! (map-get? escrow-accounts escrow-id) (err u404))))
        (and
            (is-eq (get status escrow-data) "locked")
            (or (is-eq caller (get passenger escrow-data)) 
                (is-eq caller (get driver escrow-data))
                (is-escrow-expired escrow-data)))))

(define-private (distribute-dispute-rewards (escrow-id uint) (winning-side bool))
    (let ((dispute-info (unwrap! (map-get? dispute-details escrow-id) (err u404)))
          (total-stake (get total-stake dispute-info)))
        ;; Simplified reward distribution - in production would iterate through all voters
        (ok total-stake)))

(define-private (update-user-balance (user principal) (amount uint) (add bool))
    (let ((current-balance (default-to u0 (map-get? user-balances user))))
        (if add
            (map-set user-balances user (+ current-balance amount))
            (if (>= current-balance amount)
                (map-set user-balances user (- current-balance amount))
                (err err-insufficient-funds)))))

;; public functions
(define-public (create-escrow (ride-id uint) (driver principal) (amount uint))
    (let ((escrow-id (var-get next-escrow-id))
          (platform-fee (calculate-platform-fee amount))
          (total-required (+ amount platform-fee)))
        
        (asserts! (not (var-get contract-paused)) err-unauthorized)
        (asserts! (>= amount min-escrow-amount) err-invalid-parameters)
        (asserts! (> ride-id u0) err-invalid-parameters)
        
        ;; Transfer funds to contract
        (try! (stx-transfer? total-required tx-sender (as-contract tx-sender)))
        
        ;; Create escrow record
        (map-set escrow-accounts escrow-id {
            ride-id: ride-id,
            passenger: tx-sender,
            driver: driver,
            amount: amount,
            platform-fee: platform-fee,
            status: "locked",
            created-at: stacks-block-height,
            timeout-at: (+ stacks-block-height escrow-timeout-blocks),
            released-at: none,
            dispute-reason: none
        })
        
        ;; Update contract state
        (var-set next-escrow-id (+ escrow-id u1))
        (var-set total-escrowed (+ (var-get total-escrowed) amount))
        
        (ok escrow-id)))

(define-public (release-payment (escrow-id uint))
    (let ((escrow-data (unwrap! (map-get? escrow-accounts escrow-id) err-not-found)))
        
        (asserts! (can-release-payment escrow-id tx-sender) err-unauthorized)
        (asserts! (is-eq (get status escrow-data) "locked") err-payment-released)
        
        ;; Transfer payment to driver
        (try! (as-contract (stx-transfer? (get amount escrow-data) tx-sender (get driver escrow-data))))
        
        ;; Update platform treasury
        (var-set platform-treasury (+ (var-get platform-treasury) (get platform-fee escrow-data)))
        
        ;; Update escrow status
        (map-set escrow-accounts escrow-id (merge escrow-data {
            status: "released",
            released-at: (some stacks-block-height)
        }))
        
        ;; Update contract stats
        (var-set total-escrowed (- (var-get total-escrowed) (get amount escrow-data)))
        
        (ok true)))

(define-public (refund-payment (escrow-id uint))
    (let ((escrow-data (unwrap! (map-get? escrow-accounts escrow-id) err-not-found)))
        
        (asserts! (is-eq (get status escrow-data) "locked") err-payment-released)
        (asserts! (or (is-eq tx-sender (get passenger escrow-data))
                     (is-escrow-expired escrow-data)) err-unauthorized)
        
        ;; Refund to passenger (including platform fee)
        (let ((refund-amount (+ (get amount escrow-data) (get platform-fee escrow-data))))
            (try! (as-contract (stx-transfer? refund-amount tx-sender (get passenger escrow-data)))))
        
        ;; Update escrow status
        (map-set escrow-accounts escrow-id (merge escrow-data {
            status: "refunded",
            released-at: (some stacks-block-height)
        }))
        
        ;; Update contract stats
        (var-set total-escrowed (- (var-get total-escrowed) (get amount escrow-data)))
        
        (ok true)))

(define-public (initiate-dispute (escrow-id uint) (reason (string-ascii 200)))
    (let ((escrow-data (unwrap! (map-get? escrow-accounts escrow-id) err-not-found)))
        
        (asserts! (is-eq (get status escrow-data) "locked") err-payment-released)
        (asserts! (or (is-eq tx-sender (get passenger escrow-data)) 
                     (is-eq tx-sender (get driver escrow-data))) err-unauthorized)
        
        ;; Update escrow to disputed status
        (map-set escrow-accounts escrow-id (merge escrow-data {
            status: "disputed",
            dispute-reason: (some reason)
        }))
        
        ;; Initialize dispute tracking
        (map-set dispute-details escrow-id {
            total-votes: u0,
            driver-votes: u0,
            passenger-votes: u0,
            total-stake: u0,
            resolution-deadline: (+ stacks-block-height dispute-timeout-blocks),
            resolved: false
        })
        
        (var-set total-disputes (+ (var-get total-disputes) u1))
        
        (ok true)))

(define-public (vote-on-dispute (escrow-id uint) (vote-for-driver bool) (stake-amount uint))
    (let ((escrow-data (unwrap! (map-get? escrow-accounts escrow-id) err-not-found))
          (dispute-info (unwrap! (map-get? dispute-details escrow-id) err-not-found)))
        
        (asserts! (is-eq (get status escrow-data) "disputed") err-unauthorized)
        (asserts! (not (get resolved dispute-info)) err-unauthorized)
        (asserts! (<= stacks-block-height (get resolution-deadline dispute-info)) err-escrow-expired)
        (asserts! (> stake-amount u0) err-invalid-parameters)
        
        ;; Ensure voter hasn't already voted
        (asserts! (is-none (map-get? dispute-votes (+ (* escrow-id u1000000) (get-voucher-principal tx-sender)))) err-already-exists)
        
        ;; Transfer stake to contract
        (try! (stx-transfer? stake-amount tx-sender (as-contract tx-sender)))
        
        ;; Record vote
        (map-set dispute-votes (+ (* escrow-id u1000000) (get-voucher-principal tx-sender)) {
            voter: tx-sender,
            vote-for-driver: vote-for-driver,
            stake: stake-amount
        })
        
        ;; Update dispute statistics
        (map-set dispute-details escrow-id (merge dispute-info {
            total-votes: (+ (get total-votes dispute-info) u1),
            driver-votes: (if vote-for-driver (+ (get driver-votes dispute-info) u1) (get driver-votes dispute-info)),
            passenger-votes: (if vote-for-driver (get passenger-votes dispute-info) (+ (get passenger-votes dispute-info) u1)),
            total-stake: (+ (get total-stake dispute-info) stake-amount)
        }))
        
        (ok true)))

(define-public (resolve-dispute (escrow-id uint))
    (let ((escrow-data (unwrap! (map-get? escrow-accounts escrow-id) err-not-found))
          (dispute-info (unwrap! (map-get? dispute-details escrow-id) err-not-found)))
        
        (asserts! (is-eq (get status escrow-data) "disputed") err-unauthorized)
        (asserts! (not (get resolved dispute-info)) err-unauthorized)
        (asserts! (> stacks-block-height (get resolution-deadline dispute-info)) err-unauthorized)
        
        (let ((driver-wins (> (get driver-votes dispute-info) (get passenger-votes dispute-info))))
            ;; Transfer funds based on vote outcome
            (if driver-wins
                (try! (as-contract (stx-transfer? (get amount escrow-data) tx-sender (get driver escrow-data))))
                (try! (as-contract (stx-transfer? (get amount escrow-data) tx-sender (get passenger escrow-data)))))
            
            ;; Update escrow status
            (map-set escrow-accounts escrow-id (merge escrow-data {
                status: (if driver-wins "released" "refunded"),
                released-at: (some stacks-block-height)
            }))
            
            ;; Mark dispute as resolved
            (map-set dispute-details escrow-id (merge dispute-info {
                resolved: true
            }))
            
            ;; Distribute rewards to winning voters
            (try! (distribute-dispute-rewards escrow-id driver-wins))
            
            (ok driver-wins))))

(define-public (withdraw-balance)
    (let ((balance (default-to u0 (map-get? user-balances tx-sender))))
        (asserts! (> balance u0) err-insufficient-funds)
        
        ;; Transfer balance to user
        (try! (as-contract (stx-transfer? balance tx-sender tx-sender)))
        
        ;; Clear user balance
        (map-delete user-balances tx-sender)
        
        (ok balance)))

(define-public (emergency-pause (paused bool))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (var-set contract-paused paused)
        (ok paused)))

;; read-only functions
(define-read-only (get-escrow-details (escrow-id uint))
    (map-get? escrow-accounts escrow-id))

(define-read-only (get-user-balance (user principal))
    (default-to u0 (map-get? user-balances user)))

(define-read-only (get-dispute-info (escrow-id uint))
    (map-get? dispute-details escrow-id))

(define-read-only (get-contract-stats)
    {
        total-escrowed: (var-get total-escrowed),
        total-disputes: (var-get total-disputes),
        next-escrow-id: (var-get next-escrow-id),
        platform-treasury: (var-get platform-treasury),
        contract-paused: (var-get contract-paused)
    })

(define-read-only (calculate-escrow-total (amount uint))
    (+ amount (calculate-platform-fee amount)))

(define-read-only (get-platform-fee-rate)
    platform-fee-basis-points)

;; private helper function
(define-private (get-voucher-principal (user principal))
    ;; Convert principal to uint for mapping purposes - simplified implementation
    u1)

