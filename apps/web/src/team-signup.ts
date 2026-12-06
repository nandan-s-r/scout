/** Workspace access is independently enforced against the verified Auth email on the server. */
export function teamSignupEmail(value: string): string {
  const email = value.trim().toLowerCase();
  if (email.length > 254 || !/^[^\s@]+@247vc\.in$/.test(email)) {
    throw new Error("Use your @247vc.in work email to join Scout.");
  }
  return email;
}
