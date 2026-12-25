//// Shamir's Secret Sharing over GF(2^8), applied byte-wise.
////
//// For every byte s of the secret a random polynomial of degree k − 1 is
//// drawn with constant term s. Share number x receives f(x) for each byte.
//// Any k shares determine the polynomials (Lagrange interpolation) and so
//// the secret; any k − 1 shares are consistent with *every* possible secret,
//// which is why the scheme is information-theoretically secure.
////
//// Shares are also a Reed–Solomon codeword: with m > k shares the extra
//// points can be used to detect — and, while fewer than (m − k + 1) / 2 are
//// wrong, to pinpoint — damaged or forged shares. See `audit`.

import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import heirloom/gf256

const poly = gf256.shamir_poly

/// One share: the x coordinate (1..255) and the y value for every byte.
pub type Point {
  Point(x: Int, ys: List(Int))
}

pub type SplitError {
  ThresholdTooSmall
  ThresholdAboveShares
  TooManyShares
  EmptySecret
  NotEnoughRandomness(needed: Int, got: Int)
}

pub type CombineError {
  NoShares
  DuplicateIndex(x: Int)
  InvalidIndex(x: Int)
  LengthMismatch
}

/// How many random bytes `split` consumes.
pub fn randomness_needed(secret_length: Int, threshold: Int) -> Int {
  secret_length * int.max(threshold - 1, 0)
}

/// Splits `secret` into `shares` points, any `threshold` of which recover it.
///
/// `random` must hold at least `randomness_needed(..)` bytes from a
/// cryptographically secure source; it is a parameter (not drawn here) so the
/// core stays pure and deterministic tests are possible.
pub fn split(
  secret: List(Int),
  threshold k: Int,
  shares n: Int,
  random random: List(Int),
) -> Result(List(Point), SplitError) {
  let needed = randomness_needed(list.length(secret), k)
  let got = list.length(random)
  case secret {
    _ if k < 2 -> Error(ThresholdTooSmall)
    _ if k > n -> Error(ThresholdAboveShares)
    _ if n > 255 -> Error(TooManyShares)
    [] -> Error(EmptySecret)
    _ if got < needed -> Error(NotEnoughRandomness(needed, got))
    _ -> {
      let polynomials = build_polynomials(secret, random, k - 1, [])
      int.range(from: 1, to: n + 1, with: [], run: fn(acc, x) {
        let ys = list.map(polynomials, gf256.eval_poly(_, x, poly))
        [Point(x, ys), ..acc]
      })
      |> list.reverse
      |> Ok
    }
  }
}

fn build_polynomials(
  secret: List(Int),
  random: List(Int),
  degree: Int,
  acc: List(List(Int)),
) -> List(List(Int)) {
  case secret {
    [] -> list.reverse(acc)
    [s, ..rest] -> {
      let coefficients = [s, ..list.take(random, degree)]
      build_polynomials(rest, list.drop(random, degree), degree, [
        coefficients,
        ..acc
      ])
    }
  }
}

/// Recovers the secret from the given points (the constant terms).
/// Every point is used; pass exactly `threshold` points, or more if they are
/// known to be consistent (see `audit` otherwise).
pub fn combine(points: List(Point)) -> Result(List(Int), CombineError) {
  interpolate_at(points, 0)
}

/// Evaluates the unique polynomial through `points` at `x`, byte-wise.
pub fn interpolate_at(
  points: List(Point),
  x: Int,
) -> Result(List(Int), CombineError) {
  use _ <- result.try(validate(points))
  let xs = list.map(points, fn(p) { p.x })
  let weights =
    list.map(xs, fn(xi) {
      // Lagrange basis l_i(x) = Π_{j≠i} (x − x_j) / (x_i − x_j).
      let #(top, bottom) =
        list.fold(xs, #(1, 1), fn(acc, xj) {
          case xj == xi {
            True -> acc
            False -> #(
              gf256.mul(acc.0, gf256.sub(x, xj), poly),
              gf256.mul(acc.1, gf256.sub(xi, xj), poly),
            )
          }
        })
      let assert Ok(weight) = gf256.div(top, bottom, poly)
      weight
    })
  let assert [first, ..] = points
  let zero = list.map(first.ys, fn(_) { 0 })
  list.zip(points, weights)
  |> list.fold(zero, fn(acc, pair) {
    let #(point, weight) = pair
    list.map2(acc, point.ys, fn(a, y) {
      gf256.add(a, gf256.mul(y, weight, poly))
    })
  })
  |> Ok
}

fn validate(points: List(Point)) -> Result(Nil, CombineError) {
  case points {
    [] -> Error(NoShares)
    [first, ..] -> {
      let length = list.length(first.ys)
      list.try_fold(points, [], fn(seen, p) {
        case p.x < 1 || p.x > 255, list.contains(seen, p.x) {
          True, _ -> Error(InvalidIndex(p.x))
          _, True -> Error(DuplicateIndex(p.x))
          _, _ ->
            case list.length(p.ys) == length {
              True -> Ok([p.x, ..seen])
              False -> Error(LengthMismatch)
            }
        }
      })
      |> result.replace(Nil)
    }
  }
}

/// Result of cross-checking more shares than the threshold.
pub type Audit {
  Audit(
    secret: List(Int),
    /// x of every share that lies on the winning polynomial.
    consistent: List(Int),
    /// x of every share that does not — damaged, mistyped or forged.
    suspicious: List(Int),
    /// How many wrong shares the given set can always pinpoint.
    tolerates: Int,
    /// True when two different polynomials explain the shares equally well,
    /// i.e. there are too many bad shares to know which ones are bad.
    ambiguous: Bool,
  )
}

/// The most k-subsets `audit` will try when decoding fails.
pub const audit_subset_limit = 5000

/// Recovers the secret from `points` using the known `threshold`, and checks
/// every extra share against the result.
///
/// Up to (m − k) / 2 bad shares among m are always found, however large the
/// set is: see `locate`. With more bad shares than that nothing is certain,
/// but a small set can still be searched. Each k-subset then defines a
/// candidate polynomial, and the one passing through the most shares wins. A
/// tie is reported as ambiguous.
pub fn audit(
  points: List(Point),
  threshold k: Int,
) -> Result(Audit, CombineError) {
  use _ <- result.try(validate(points))
  let m = list.length(points)
  let tolerates = { m - k } / 2
  use <- bool.guard(m < k, Error(NoShares))
  let good = drop_bad(points, k) |> result.unwrap([])
  let #(best, ambiguous) = case list.length(good) >= m - tolerates {
    True -> #(good, False)
    False ->
      case binomial_at_most(m, int.min(k, m - k), audit_subset_limit) {
        True -> {
          let subsets = list.combinations(points, k)
          let #(best, _, tie) = search(subsets, points, m, #([], -1, False))
          #(best, tie)
        }
        False -> #(points, True)
      }
  }
  let consistent = list.map(best, fn(p) { p.x })
  let suspicious =
    points
    |> list.map(fn(p) { p.x })
    |> list.filter(fn(x) { !list.contains(consistent, x) })
  use secret <- result.try(combine(list.take(best, k)))
  Ok(Audit(secret:, consistent:, suspicious:, tolerates:, ambiguous:))
}

/// Returns the agreeing points of the best candidate, their count and whether
/// another candidate with a *different* agreeing set tied with it.
fn search(
  subsets: List(List(Point)),
  points: List(Point),
  m: Int,
  best: #(List(Point), Int, Bool),
) -> #(List(Point), Int, Bool) {
  case subsets {
    [] -> best
    [subset, ..rest] -> {
      let agreeing =
        list.filter(points, fn(p) {
          list.contains(subset, p) || interpolate_at(subset, p.x) == Ok(p.ys)
        })
      let count = list.length(agreeing)
      let #(best_points, best_count, tie) = best
      let next = case count > best_count, count == best_count {
        True, _ -> #(agreeing, count, False)
        _, True -> #(
          best_points,
          best_count,
          tie || !same_xs(agreeing, best_points),
        )
        _, _ -> best
      }
      case count == m {
        True -> next
        False -> search(rest, points, m, next)
      }
    }
  }
}

fn same_xs(a: List(Point), b: List(Point)) -> Bool {
  list.map(a, fn(p) { p.x }) == list.map(b, fn(p) { p.x })
}

/// Whether "n choose r" is at most `limit`, for r ≤ n / 2.
fn binomial_at_most(n: Int, r: Int, limit: Int) -> Bool {
  binomial_loop(n, r, limit, 0, 1)
}

fn binomial_loop(n: Int, r: Int, limit: Int, i: Int, value: Int) -> Bool {
  case value > limit, i >= r {
    True, _ -> False
    _, True -> True
    _, _ -> binomial_loop(n, r, limit, i + 1, value * { n - i } / { i + 1 })
  }
}

/// Removes bad shares until the rest lie on one polynomial per byte.
fn drop_bad(points: List(Point), k: Int) -> Result(List(Point), Nil) {
  let #(base, extra) = list.split(points, k)
  case first_mismatch(base, extra) {
    None -> Ok(points)
    Some(column) -> {
      let at_column =
        list.map(points, fn(p) {
          Point(p.x, p.ys |> list.drop(column) |> list.take(1))
        })
      use bad <- result.try(locate(at_column, k))
      points
      |> list.filter(fn(p) { !list.contains(bad, p.x) })
      |> drop_bad(k)
    }
  }
}

/// The first byte position where a share in `extra` is off the polynomial
/// through `base`.
fn first_mismatch(base: List(Point), extra: List(Point)) -> Option(Int) {
  case extra {
    [] -> None
    [p, ..rest] ->
      case interpolate_at(base, p.x) {
        Ok(ys) if ys == p.ys -> first_mismatch(base, rest)
        Ok(ys) ->
          list.zip(ys, p.ys)
          |> list.take_while(fn(pair) { pair.0 == pair.1 })
          |> list.length
          |> Some
        Error(_) -> None
      }
  }
}

/// Berlekamp–Welch: finds the wrong shares of a single byte.
///
/// Let E be a polynomial that is zero at every wrong x, with degree e and
/// leading coefficient 1, and let Q = P·E, where P is the wanted polynomial.
/// Then Q(x) = y·E(x) holds for every share, right or wrong, and is linear in
/// the unknown coefficients of Q and E. Wherever the solution has E(x) ≠ 0 the
/// share is right, which leaves enough of them to interpolate P.
fn locate(points: List(Point), k: Int) -> Result(List(Int), Nil) {
  let e = { list.length(points) - k } / 2
  let rows =
    list.map(points, fn(p) {
      let powers = powers(p.x, e + k, 1, [])
      let y = p.ys |> list.first |> result.unwrap(0)
      let times_y = list.map(list.take(powers, e + 1), gf256.mul(_, y, poly))
      list.append(powers, times_y)
    })
  use solution <- result.try(solve(rows, e + k + e))
  let e_poly = list.append(list.drop(solution, e + k), [1])
  let right =
    points
    |> list.filter(fn(p) { gf256.eval_poly(e_poly, p.x, poly) != 0 })
    |> list.take(k)
  let bad =
    points
    |> list.filter(fn(p) { interpolate_at(right, p.x) != Ok(p.ys) })
    |> list.map(fn(p) { p.x })
  case list.length(right) == k && bad != [] && list.length(bad) <= e {
    True -> Ok(bad)
    False -> Error(Nil)
  }
}

/// [1, x, x², …], `count` of them.
fn powers(x: Int, count: Int, value: Int, acc: List(Int)) -> List(Int) {
  case count {
    0 -> list.reverse(acc)
    _ -> powers(x, count - 1, gf256.mul(value, x, poly), [value, ..acc])
  }
}

/// Solves a linear system over GF(2^8) by Gaussian elimination. Each row holds
/// `unknowns` coefficients and the right-hand side. Unknowns the system leaves
/// open are set to zero.
fn solve(rows: List(List(Int)), unknowns: Int) -> Result(List(Int), Nil) {
  case unknowns {
    0 ->
      case list.all(rows, fn(row) { row == [0] }) {
        True -> Ok([])
        False -> Error(Nil)
      }
    _ -> {
      let #(zero, others) = list.partition(rows, starts_with_zero)
      case others {
        [] -> {
          use later <- result.map(solve(list.map(rows, tail), unknowns - 1))
          [0, ..later]
        }
        [pivot, ..others] -> {
          let assert Ok(scale) = gf256.inverse(head(pivot), poly)
          let pivot = list.map(tail(pivot), gf256.mul(_, scale, poly))
          let reduced =
            list.map(others, fn(row) {
              let factor = head(row)
              list.map2(tail(row), pivot, fn(a, b) {
                gf256.sub(a, gf256.mul(b, factor, poly))
              })
            })
          let rows = list.append(list.map(zero, tail), reduced)
          use later <- result.map(solve(rows, unknowns - 1))
          // pivot · [later, 1] = 0, solved for this unknown.
          let value =
            list.map2(pivot, list.append(later, [1]), fn(a, b) {
              gf256.mul(a, b, poly)
            })
            |> list.fold(0, gf256.add)
          [value, ..later]
        }
      }
    }
  }
}

fn starts_with_zero(row: List(Int)) -> Bool {
  head(row) == 0
}

fn head(row: List(Int)) -> Int {
  row |> list.first |> result.unwrap(0)
}

fn tail(row: List(Int)) -> List(Int) {
  list.drop(row, 1)
}
