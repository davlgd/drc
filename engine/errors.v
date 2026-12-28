module engine

import json2

// ApiError is an error status returned by the engine. It carries the HTTP
// status so callers can react to a missing object without matching on text.
pub struct ApiError {
pub:
	status  int
	message string
}

// msg renders the engine's own wording, prefixed so its origin is clear.
pub fn (e ApiError) msg() string {
	return 'engine: ${e.message}'
}

// code is the HTTP status, which `is_not_found` reads.
pub fn (e ApiError) code() int {
	return e.status
}

// within adds what drc was doing to an error, and keeps the status of the engine.
fn within(action string, err IError) IError {
	return error_with_code('${action}: ${err.msg()}', if is_answer(err) { err.code() } else { 0 })
}

// is_not_found reports whether err is the engine saying an object does not
// exist.
pub fn is_not_found(err IError) bool {
	return err.code() == 404
}

// is_about_the_target reports whether the engine refused because of what a request was
// about, such as a container that does not exist or does not run.
pub fn is_about_the_target(err IError) bool {
	return err.code() in [404, 409]
}

// is_answer reports whether err is what the engine said, rather than the failure to
// reach it or to read it.
pub fn is_answer(err IError) bool {
	return err is ApiError
}

// api_error turns the engine's JSON error body into a typed error.
fn api_error(status int, body []u8) ApiError {
	text := body.bytestr().trim_space()

	if decoded := json2.decode[ErrorBody](text) {
		if decoded.message != '' {
			return ApiError{
				status:  status
				message: decoded.message
			}
		}
	}
	return ApiError{
		status:  status
		message: if text == '' { 'HTTP ${status}' } else { text }
	}
}

// ErrorBody is the JSON shape the engine returns on failure. It is public
// because the json decoder needs to reach it from its own module.
pub struct ErrorBody {
	message string
}
