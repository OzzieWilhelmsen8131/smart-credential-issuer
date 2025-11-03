;; credential-issuer-controller
;; Controller handling business logic for credential-issuer, upgrades and permissions

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-authorized (err u101))
(define-constant err-invalid-credential (err u102))
(define-constant err-already-exists (err u103))
(define-constant err-not-found (err u104))
(define-constant err-already-revoked (err u105))
(define-constant err-invalid-issuer (err u106))
(define-constant err-expired (err u107))
(define-constant err-upgrade-disabled (err u108))

;; Data Variables
(define-data-var contract-admin principal contract-owner)
(define-data-var credential-counter uint u0)
(define-data-var upgrade-enabled bool true)
(define-data-var minimum-validity-period uint u52560) ;; ~1 year in blocks

;; Data Maps
(define-map authorized-issuers principal bool)
(define-map credentials
  { credential-id: uint }
  {
    holder: principal,
    issuer: principal,
    credential-type: (string-ascii 50),
    issued-at: uint,
    expires-at: uint,
    metadata-hash: (buff 32),
    revoked: bool,
    revoked-at: (optional uint),
    revocation-reason: (optional (string-ascii 100))
  }
)

(define-map holder-credentials
  { holder: principal, index: uint }
  uint
)

(define-map holder-credential-count principal uint)

(define-map issuer-statistics
  principal
  {
    total-issued: uint,
    total-revoked: uint,
    active-credentials: uint
  }
)

(define-map credential-types (string-ascii 50) bool)

;; Authorization Functions
(define-private (is-contract-admin (caller principal))
  (is-eq caller (var-get contract-admin))
)

(define-private (is-authorized-issuer (caller principal))
  (default-to false (map-get? authorized-issuers caller))
)

(define-private (is-credential-issuer (caller principal) (credential-id uint))
  (match (map-get? credentials { credential-id: credential-id })
    cred (is-eq caller (get issuer cred))
    false
  )
)

;; Admin Functions
(define-public (set-contract-admin (new-admin principal))
  (begin
    (asserts! (is-contract-admin tx-sender) err-owner-only)
    (ok (var-set contract-admin new-admin))
  )
)

(define-public (add-authorized-issuer (issuer principal))
  (begin
    (asserts! (is-contract-admin tx-sender) err-owner-only)
    (ok (map-set authorized-issuers issuer true))
  )
)

(define-public (remove-authorized-issuer (issuer principal))
  (begin
    (asserts! (is-contract-admin tx-sender) err-owner-only)
    (ok (map-delete authorized-issuers issuer))
  )
)

(define-public (toggle-upgrade-capability (enabled bool))
  (begin
    (asserts! (is-contract-admin tx-sender) err-owner-only)
    (ok (var-set upgrade-enabled enabled))
  )
)

(define-public (set-minimum-validity-period (blocks uint))
  (begin
    (asserts! (is-contract-admin tx-sender) err-owner-only)
    (ok (var-set minimum-validity-period blocks))
  )
)

(define-public (register-credential-type (cred-type (string-ascii 50)))
  (begin
    (asserts! (is-contract-admin tx-sender) err-owner-only)
    (ok (map-set credential-types cred-type true))
  )
)

;; Core Credential Functions
(define-public (issue-credential
  (holder principal)
  (credential-type (string-ascii 50))
  (validity-blocks uint)
  (metadata-hash (buff 32))
)
  (let
    (
      (credential-id (+ (var-get credential-counter) u1))
      (current-block stacks-block-height)
      (expires-at (+ stacks-block-height validity-blocks))
      (issuer tx-sender)
    )
    (asserts! (is-authorized-issuer issuer) err-not-authorized)
    (asserts! (>= validity-blocks (var-get minimum-validity-period)) err-invalid-credential)
    
    ;; Store credential
    (map-set credentials
      { credential-id: credential-id }
      {
        holder: holder,
        issuer: issuer,
        credential-type: credential-type,
        issued-at: current-block,
        expires-at: expires-at,
        metadata-hash: metadata-hash,
        revoked: false,
        revoked-at: none,
        revocation-reason: none
      }
    )
    
    ;; Update holder index
    (let
      (
        (holder-count (default-to u0 (map-get? holder-credential-count holder)))
      )
      (map-set holder-credentials
        { holder: holder, index: holder-count }
        credential-id
      )
      (map-set holder-credential-count holder (+ holder-count u1))
    )
    
    ;; Update issuer statistics
    (let
      (
        (stats (default-to
          { total-issued: u0, total-revoked: u0, active-credentials: u0 }
          (map-get? issuer-statistics issuer)
        ))
      )
      (map-set issuer-statistics issuer {
        total-issued: (+ (get total-issued stats) u1),
        total-revoked: (get total-revoked stats),
        active-credentials: (+ (get active-credentials stats) u1)
      })
    )
    
    (var-set credential-counter credential-id)
    (ok credential-id)
  )
)

(define-public (revoke-credential
  (credential-id uint)
  (reason (string-ascii 100))
)
  (let
    (
      (credential (unwrap! (map-get? credentials { credential-id: credential-id }) err-not-found))
      (issuer (get issuer credential))
    )
    (asserts! (is-eq tx-sender issuer) err-not-authorized)
    (asserts! (not (get revoked credential)) err-already-revoked)
    
    ;; Update credential
    (map-set credentials
      { credential-id: credential-id }
      (merge credential {
        revoked: true,
        revoked-at: (some stacks-block-height),
        revocation-reason: (some reason)
      })
    )
    
    ;; Update issuer statistics
    (let
      (
        (stats (unwrap! (map-get? issuer-statistics issuer) err-invalid-issuer))
      )
      (map-set issuer-statistics issuer {
        total-issued: (get total-issued stats),
        total-revoked: (+ (get total-revoked stats) u1),
        active-credentials: (- (get active-credentials stats) u1)
      })
    )
    
    (ok true)
  )
)

;; Read-only Functions
(define-read-only (get-credential (credential-id uint))
  (ok (map-get? credentials { credential-id: credential-id }))
)

(define-read-only (verify-credential (credential-id uint))
  (match (map-get? credentials { credential-id: credential-id })
    credential
      (ok {
        valid: (and
          (not (get revoked credential))
          (< stacks-block-height (get expires-at credential))
        ),
        revoked: (get revoked credential),
        expired: (>= stacks-block-height (get expires-at credential))
      })
    err-not-found
  )
)

(define-read-only (get-credential-holder (credential-id uint))
  (match (map-get? credentials { credential-id: credential-id })
    credential (ok (get holder credential))
    err-not-found
  )
)

(define-read-only (get-credential-issuer (credential-id uint))
  (match (map-get? credentials { credential-id: credential-id })
    credential (ok (get issuer credential))
    err-not-found
  )
)

(define-read-only (get-holder-credential-count (holder principal))
  (ok (default-to u0 (map-get? holder-credential-count holder)))
)

(define-read-only (get-holder-credential-at-index (holder principal) (index uint))
  (ok (map-get? holder-credentials { holder: holder, index: index }))
)

(define-read-only (get-issuer-statistics (issuer principal))
  (ok (map-get? issuer-statistics issuer))
)

(define-read-only (is-issuer-authorized (issuer principal))
  (ok (is-authorized-issuer issuer))
)

(define-read-only (get-contract-admin)
  (ok (var-get contract-admin))
)

(define-read-only (get-credential-counter)
  (ok (var-get credential-counter))
)

(define-read-only (is-upgrade-enabled)
  (ok (var-get upgrade-enabled))
)

(define-read-only (get-minimum-validity-period)
  (ok (var-get minimum-validity-period))
)

;; Initialize contract owner as authorized issuer
(map-set authorized-issuers contract-owner true)

;; title: credential-issuer-controller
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

