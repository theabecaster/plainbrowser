package httpx

import "fmt"

// typeOf names a value's Go type. Log lines carry it instead of error text,
// because error text can quote request data (operations 9.4).
func typeOf(v any) string { return fmt.Sprintf("%T", v) }
