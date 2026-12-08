// @ts-nocheck -- queries backend tables not yet in the generated types
export type DocumentAuditEvent = 'preview' | 'download';

/** Map a document event to the stored audit action. */
export function documentAuditAction(event: DocumentAuditEvent) {
  return event === 'preview' ? 'view' as const : 'export' as const;
}

/** Record an invoice/receipt preview or PDF download in the audit trail. Never throws. */
export async function logDocumentEvent(kind: 'invoice' | 'receipt', id: string, number: string, event: DocumentAuditEvent) {
  try {
    // Load the client only when an event is actually logged; pure helpers remain testable without app env.
    const { supabase } = await import('@/integrations/supabase/client');
    const { data } = await supabase.auth.getUser();
    const user = data.user;
    if (!user) return;
    const { data: businessId, error: businessError } = await supabase.rpc('current_business_id');
    if (businessError || !businessId) return;
    const { error } = await supabase.from('audit_logs').insert({
      user_id: user.id,
      user_email: user.email ?? null,
      business_id: businessId,
      action: documentAuditAction(event),
      entity_type: kind === 'invoice' ? 'invoices' : 'receipts',
      entity_id: id,
      metadata: { event, document_number: number, format: event === 'download' ? 'pdf' : 'screen', business_id: businessId },
      user_agent: navigator.userAgent,
    });
    if (error) console.error('[document-audit] failed to log', event, error);
  } catch (e) {
    console.error('[document-audit] failed to log', event, e);
  }
}
