;; Ride Matching Smart Contract
;; Algorithm for matching drivers and passengers efficiently in a decentralized ride sharing platform

;; constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-already-exists (err u102))
(define-constant err-invalid-parameters (err u103))
(define-constant err-unauthorized (err u104))
(define-constant err-ride-completed (err u105))
(define-constant err-ride-cancelled (err u106))
(define-constant max-distance u1000000) ;; Maximum distance for matching in meters
(define-constant max-rides-per-user u10) ;; Maximum active rides per user

;; data structures
(define-map drivers principal {
    location-lat: int,
    location-lng: int,
    vehicle-type: (string-ascii 20),
    seats-available: uint,
    price-per-km: uint,
    rating: uint,
    total-rides: uint,
    is-available: bool,
    last-updated: uint
})

(define-map passengers principal {
    pickup-lat: int,
    pickup-lng: int,
    destination-lat: int,
    destination-lng: int,
    passenger-count: uint,
    max-price: uint,
    preferred-vehicle: (string-ascii 20),
    rating: uint,
    total-rides: uint,
    is-active: bool,
    created-at: uint
})

(define-map ride-matches uint {
    driver: principal,
    passenger: principal,
    pickup-lat: int,
    pickup-lng: int,
    destination-lat: int,
    destination-lng: int,
    distance: uint,
    price: uint,
    status: (string-ascii 20), ;; "pending", "accepted", "active", "completed", "cancelled"
    created-at: uint,
    accepted-at: (optional uint),
    completed-at: (optional uint)
})

(define-map driver-active-rides principal (list 10 uint))
(define-map passenger-active-rides principal (list 10 uint))

;; data vars
(define-data-var next-ride-id uint u1)
(define-data-var total-matches uint u0)
(define-data-var contract-active bool true)

;; private functions
(define-private (calculate-distance (lat1 int) (lng1 int) (lat2 int) (lng2 int))
    ;; Simplified distance calculation - in production would use proper geospatial math
    (let ((lat-diff (if (> lat1 lat2) (- lat1 lat2) (- lat2 lat1)))
          (lng-diff (if (> lng1 lng2) (- lng1 lng2) (- lng2 lng1))))
        (+ (* lat-diff lat-diff) (* lng-diff lng-diff))))

(define-private (is-within-range (driver-lat int) (driver-lng int) (pickup-lat int) (pickup-lng int))
    (< (calculate-distance driver-lat driver-lng pickup-lat pickup-lng) max-distance))

(define-private (calculate-ride-price (distance uint) (price-per-km uint))
    (/ (* distance price-per-km) u1000)) ;; Convert to proper units

(define-private (is-driver-suitable (driver-data {location-lat: int, location-lng: int, vehicle-type: (string-ascii 20), seats-available: uint, price-per-km: uint, rating: uint, total-rides: uint, is-available: bool, last-updated: uint})
                                  (passenger-data {pickup-lat: int, pickup-lng: int, destination-lat: int, destination-lng: int, passenger-count: uint, max-price: uint, preferred-vehicle: (string-ascii 20), rating: uint, total-rides: uint, is-active: bool, created-at: uint}))
    (and
        (get is-available driver-data)
        (>= (get seats-available driver-data) (get passenger-count passenger-data))
        (is-within-range (get location-lat driver-data) (get location-lng driver-data) 
                        (get pickup-lat passenger-data) (get pickup-lng passenger-data))
        (or (is-eq (get preferred-vehicle passenger-data) "") 
            (is-eq (get preferred-vehicle passenger-data) (get vehicle-type driver-data)))))

(define-private (add-ride-to-user (user principal) (ride-id uint) (is-driver bool))
    (let ((current-rides (if is-driver 
                            (default-to (list) (map-get? driver-active-rides user))
                            (default-to (list) (map-get? passenger-active-rides user)))))
        (if is-driver
            (map-set driver-active-rides user (unwrap! (as-max-len? (append current-rides ride-id) u10) (err u999)))
            (map-set passenger-active-rides user (unwrap! (as-max-len? (append current-rides ride-id) u10) (err u999))))))

;; public functions
(define-public (register-driver (location-lat int) (location-lng int) (vehicle-type (string-ascii 20)) (seats uint) (price-per-km uint))
    (begin
        (asserts! (> seats u0) err-invalid-parameters)
        (asserts! (> price-per-km u0) err-invalid-parameters)
        (asserts! (var-get contract-active) err-unauthorized)
        (map-set drivers tx-sender {
            location-lat: location-lat,
            location-lng: location-lng,
            vehicle-type: vehicle-type,
            seats-available: seats,
            price-per-km: price-per-km,
            rating: u500, ;; Default rating out of 1000
            total-rides: u0,
            is-available: true,
            last-updated: stacks-block-height
        })
        (ok true)))

(define-public (update-driver-location (location-lat int) (location-lng int))
    (let ((driver-data (unwrap! (map-get? drivers tx-sender) err-not-found)))
        (map-set drivers tx-sender (merge driver-data {
            location-lat: location-lat,
            location-lng: location-lng,
            last-updated: stacks-block-height
        }))
        (ok true)))

(define-public (set-driver-availability (available bool))
    (let ((driver-data (unwrap! (map-get? drivers tx-sender) err-not-found)))
        (map-set drivers tx-sender (merge driver-data {
            is-available: available,
            last-updated: stacks-block-height
        }))
        (ok true)))

(define-public (submit-ride-request (pickup-lat int) (pickup-lng int) (destination-lat int) (destination-lng int) 
                                  (passenger-count uint) (max-price uint) (preferred-vehicle (string-ascii 20)))
    (begin
        (asserts! (> passenger-count u0) err-invalid-parameters)
        (asserts! (> max-price u0) err-invalid-parameters)
        (asserts! (var-get contract-active) err-unauthorized)
        (map-set passengers tx-sender {
            pickup-lat: pickup-lat,
            pickup-lng: pickup-lng,
            destination-lat: destination-lat,
            destination-lng: destination-lng,
            passenger-count: passenger-count,
            max-price: max-price,
            preferred-vehicle: preferred-vehicle,
            rating: u500, ;; Default rating
            total-rides: u0,
            is-active: true,
            created-at: stacks-block-height
        })
        (ok true)))

(define-public (create-ride-match (driver principal) (passenger principal))
    (let ((driver-data (unwrap! (map-get? drivers driver) err-not-found))
          (passenger-data (unwrap! (map-get? passengers passenger) err-not-found))
          (ride-id (var-get next-ride-id))
          (distance (calculate-distance (get pickup-lat passenger-data) (get pickup-lng passenger-data)
                                       (get destination-lat passenger-data) (get destination-lng passenger-data)))
          (price (calculate-ride-price distance (get price-per-km driver-data))))
        
        (asserts! (is-driver-suitable driver-data passenger-data) err-invalid-parameters)
        (asserts! (<= price (get max-price passenger-data)) err-invalid-parameters)
        
        ;; Create the ride match
        (map-set ride-matches ride-id {
            driver: driver,
            passenger: passenger,
            pickup-lat: (get pickup-lat passenger-data),
            pickup-lng: (get pickup-lng passenger-data),
            destination-lat: (get destination-lat passenger-data),
            destination-lng: (get destination-lng passenger-data),
            distance: distance,
            price: price,
            status: "pending",
            created-at: stacks-block-height,
            accepted-at: none,
            completed-at: none
        })
        
        ;; Update counters and add to active rides
        (var-set next-ride-id (+ ride-id u1))
        (var-set total-matches (+ (var-get total-matches) u1))
        (try! (add-ride-to-user driver ride-id true))
        (try! (add-ride-to-user passenger ride-id false))
        
        (ok ride-id)))

(define-public (accept-ride (ride-id uint))
    (let ((ride-data (unwrap! (map-get? ride-matches ride-id) err-not-found)))
        (asserts! (or (is-eq tx-sender (get driver ride-data)) (is-eq tx-sender (get passenger ride-data))) err-unauthorized)
        (asserts! (is-eq (get status ride-data) "pending") err-ride-completed)
        
        (map-set ride-matches ride-id (merge ride-data {
            status: "accepted",
            accepted-at: (some stacks-block-height)
        }))
        (ok true)))

(define-public (start-ride (ride-id uint))
    (let ((ride-data (unwrap! (map-get? ride-matches ride-id) err-not-found)))
        (asserts! (is-eq tx-sender (get driver ride-data)) err-unauthorized)
        (asserts! (is-eq (get status ride-data) "accepted") err-unauthorized)
        
        (map-set ride-matches ride-id (merge ride-data {
            status: "active"
        }))
        (ok true)))

(define-public (complete-ride (ride-id uint) (driver-rating uint) (passenger-rating uint))
    (let ((ride-data (unwrap! (map-get? ride-matches ride-id) err-not-found))
          (driver-info (unwrap! (map-get? drivers (get driver ride-data)) err-not-found))
          (passenger-info (unwrap! (map-get? passengers (get passenger ride-data)) err-not-found)))
        
        (asserts! (or (is-eq tx-sender (get driver ride-data)) (is-eq tx-sender (get passenger ride-data))) err-unauthorized)
        (asserts! (is-eq (get status ride-data) "active") err-unauthorized)
        (asserts! (<= driver-rating u1000) err-invalid-parameters)
        (asserts! (<= passenger-rating u1000) err-invalid-parameters)
        
        ;; Mark ride as completed
        (map-set ride-matches ride-id (merge ride-data {
            status: "completed",
            completed-at: (some stacks-block-height)
        }))
        
        ;; Update driver stats
        (map-set drivers (get driver ride-data) (merge driver-info {
            total-rides: (+ (get total-rides driver-info) u1),
            rating: (/ (+ (* (get rating driver-info) (get total-rides driver-info)) passenger-rating) 
                      (+ (get total-rides driver-info) u1))
        }))
        
        ;; Update passenger stats  
        (map-set passengers (get passenger ride-data) (merge passenger-info {
            total-rides: (+ (get total-rides passenger-info) u1),
            rating: (/ (+ (* (get rating passenger-info) (get total-rides passenger-info)) driver-rating)
                      (+ (get total-rides passenger-info) u1))
        }))
        
        (ok true)))

(define-public (cancel-ride (ride-id uint))
    (let ((ride-data (unwrap! (map-get? ride-matches ride-id) err-not-found)))
        (asserts! (or (is-eq tx-sender (get driver ride-data)) (is-eq tx-sender (get passenger ride-data))) err-unauthorized)
        (asserts! (not (is-eq (get status ride-data) "completed")) err-ride-completed)
        
        (map-set ride-matches ride-id (merge ride-data {
            status: "cancelled"
        }))
        (ok true)))

;; read-only functions
(define-read-only (get-driver-info (driver principal))
    (map-get? drivers driver))

(define-read-only (get-passenger-info (passenger principal))
    (map-get? passengers passenger))

(define-read-only (get-ride-details (ride-id uint))
    (map-get? ride-matches ride-id))

(define-read-only (get-contract-stats)
    {
        total-matches: (var-get total-matches),
        next-ride-id: (var-get next-ride-id),
        contract-active: (var-get contract-active)
    })

(define-read-only (get-user-active-rides (user principal) (is-driver bool))
    (if is-driver
        (map-get? driver-active-rides user)
        (map-get? passenger-active-rides user)))

