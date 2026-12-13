/**
 * @description  Backend of the "Send to Customer by Email" button in the View Documents modal
 *               (LWC lWC04_TestDocuSignEmbeddedSigning). Sends ONLY the documents the user ticked to the customer
 *               for signing by email.
 *
 *               EmbeddedSigningController is NOT modified: this class only CALLS its existing Preview channel.
 *               The LWC makes two calls, because DocuSign callouts are not allowed after the DML that the
 *               DocuSign package does when it saves an envelope:
 *                 1. createDraft()          -> EmbeddedSigningController.sendEnvelope(caseId, 'Preview'):
 *                                              a DRAFT envelope with all documents and values (nothing is sent).
 *                 2. sendSelectedDocuments() -> DocuSign REST API on that draft:
 *                                              a. checks it is still a draft of this Case;
 *                                              b. marks it as a partial pack (envelope custom field PARTIAL_FIELD_NAME,
 *                                                 so View Documents keeps showing the latest FULL envelope);
 *                                              c. deletes the documents that were not ticked (DocuSign removes their fields);
 *                                              d. turns the embedded customer signer into an email signer;
 *                                              e. sends the envelope.
 *               Verified by POC on Case 00814863 (envelope dd772215-...): only the ticked documents were emailed with
 *               their values, and Salesforce status tracking, Case update and signed-file write-back worked as usual.
 *               If step 2 fails, the draft stays unsent in DocuSign (the customer gets nothing) and the error is
 *               logged as a System_Action__c record on the Case.
 *               Requires the Docusign_eSign Named Credential.
 */
public without sharing class DocuSignSelectedDocumentsSender {

    // Envelope custom field that marks an envelope with only some of the documents
    public static final String PARTIAL_FIELD_NAME = 'LoanPackSelection';
    public static final String PARTIAL_FIELD_VALUE = 'Partial';
    public static final String ERROR_ACTION = 'DocuSign Send Selected Documents';
    private static final Integer TIMEOUT_MS = 120000;
    // Key of all Manager's Cheque pages in getAlreadySignedDocuments (same key as the LWC group row)
    public static final String MANAGER_CHEQUE_KEY = 'manager-cheque-group';
    private static final Integer MAX_COMPLETED_ENVELOPES = 10;

    /**
     * @description  Step 1: builds a DocuSign DRAFT with all loan documents and values (nothing is sent).
     * @return       The draft envelope Id, or null when it could not be built (for example the simulation
     *               reference is missing). In that case EmbeddedSigningController has logged the error as a
     *               System_Action__c ("please check : sendEnvelope()"); this method does not throw, so that log
     *               record is not rolled back.
     **/
    @AuraEnabled
    public static String createDraft(Id recordId) {
        return EmbeddedSigningController.sendEnvelope(recordId, EmbeddedSigningController.CHANNEL_PREVIEW);
    }

    /**
     * @description  Step 2: keeps only the ticked documents in the draft and emails it to the customer.
     * @param        documentNames         names of the ticked documents, as shown in View Documents (without .pdf).
     * @param        includeManagerCheques true when the Manager's Cheque row (all cheque pages) is ticked.
     * @return       success (Boolean), message, envelopeId, email (where DocuSign sent it), documentCount.
     **/
    @AuraEnabled
    public static Map<String, Object> sendSelectedDocuments(Id recordId, String draftEnvelopeId,
                                                            List<String> documentNames, Boolean includeManagerCheques) {
        // ---- validation (throws, nothing has changed yet) ----
        Set<String> wanted = new Set<String>();
        if (documentNames != null) {
            for (String name : documentNames) {
                if (String.isNotBlank(name)) {
                    wanted.add(normalize(name));
                }
            }
        }
        Boolean wantCheques = includeManagerCheques == true;
        if (wanted.isEmpty() && !wantCheques) {
            throw newAuraException('Tick at least one document to send.');
        }
        if (String.isBlank(draftEnvelopeId) || !Pattern.matches('[0-9a-fA-F-]{36}', draftEnvelopeId)) {
            throw newAuraException('Invalid DocuSign envelope.');
        }
        Integer owned = [
            SELECT COUNT() FROM dfsle__Envelope__c
            WHERE dfsle__DocuSignId__c = :draftEnvelopeId AND dfsle__SourceId__c = :recordId
        ];
        if (owned == 0) {
            throw newAuraException('This DocuSign envelope does not belong to this Case.');
        }

        String step = 'reading the envelope';
        HttpResponse res;
        try {
            // a. still a draft?
            res = call('GET', draftEnvelopeId, '', null);
            if (res.getStatusCode() != 200) {
                return fail(recordId, step, res);
            }
            String status = (String) ((Map<String, Object>) JSON.deserializeUntyped(res.getBody())).get('status');
            if (status != 'created') {
                return failMessage(recordId, 'The DocuSign envelope ' + draftEnvelopeId + ' is not a draft any more (status '
                                   + status + '). Nothing was sent; please try again.', null);
            }

            // b. which documents to keep / delete
            step = 'listing the documents';
            res = call('GET', draftEnvelopeId, '/documents', null);
            if (res.getStatusCode() != 200) {
                return fail(recordId, step, res);
            }
            List<Map<String, Object>> toDelete = new List<Map<String, Object>>();
            Set<String> found = new Set<String>();
            Integer kept = 0;
            Boolean chequeFound = false;
            List<Object> docs = (List<Object>) ((Map<String, Object>) JSON.deserializeUntyped(res.getBody())).get('envelopeDocuments');
            for (Object o : (docs == null ? new List<Object>() : docs)) {
                Map<String, Object> d = (Map<String, Object>) o;
                if ((String) d.get('type') != 'content') {
                    continue;
                }
                String name = normalize((String) d.get('name'));
                Boolean cheque = isManagerCheque(name);
                chequeFound = chequeFound || cheque;
                Boolean keep = cheque ? wantCheques : wanted.contains(name);
                if (keep) {
                    kept++;
                    if (!cheque) {
                        found.add(name);
                    }
                } else {
                    toDelete.add(new Map<String, Object>{ 'documentId' => d.get('documentId') });
                }
            }
            // Every ticked document must still exist (the documents are rebuilt from the current Case data)
            Set<String> missing = wanted.clone();
            missing.removeAll(found);
            if (wantCheques && !chequeFound) {
                missing.add('manager\'s cheque');
            }
            if (!missing.isEmpty() || kept == 0) {
                return failMessage(recordId, 'These documents are not in the current loan documents any more: '
                                   + String.join(new List<String>(missing), ', ')
                                   + '. The loan details may have changed; click "Generate Documents" and try again. Nothing was sent.', null);
            }

            // c. recipients
            step = 'reading the recipients';
            res = call('GET', draftEnvelopeId, '/recipients', null);
            if (res.getStatusCode() != 200) {
                return fail(recordId, step, res);
            }
            List<Object> signers = (List<Object>) ((Map<String, Object>) JSON.deserializeUntyped(res.getBody())).get('signers');
            if (signers == null || signers.isEmpty()) {
                return failMessage(recordId, 'The DocuSign draft has no signer. Nothing was sent.', null);
            }

            // d. mark as partial pack (before changing anything else)
            step = 'marking the envelope as a partial pack';
            res = call('POST', draftEnvelopeId, '/custom_fields', JSON.serialize(new Map<String, Object>{
                'textCustomFields' => new List<Object>{ new Map<String, Object>{
                    'name' => PARTIAL_FIELD_NAME, 'value' => PARTIAL_FIELD_VALUE, 'show' => 'false', 'required' => 'false'
                } }
            }));
            if (res.getStatusCode() >= 300) {
                return fail(recordId, step, res);
            }

            // e. delete the documents that were not ticked
            if (!toDelete.isEmpty()) {
                step = 'removing the documents that were not ticked';
                res = call('DELETE', draftEnvelopeId, '/documents',
                           JSON.serialize(new Map<String, Object>{ 'documents' => toDelete }));
                if (res.getStatusCode() >= 300) {
                    return fail(recordId, step, res);
                }
            }

            // f. embedded signer -> email signer
            List<Object> updates = new List<Object>();
            String email;
            for (Object o : signers) {
                Map<String, Object> s = (Map<String, Object>) o;
                email = email == null ? (String) s.get('email') : email;
                if (String.isNotBlank((String) s.get('clientUserId'))) {
                    updates.add(new Map<String, Object>{
                        'recipientId' => s.get('recipientId'), 'name' => s.get('name'),
                        'email' => s.get('email'), 'clientUserId' => ''
                    });
                }
            }
            if (!updates.isEmpty()) {
                step = 'switching the customer to an email signer';
                res = call('PUT', draftEnvelopeId, '/recipients', JSON.serialize(new Map<String, Object>{ 'signers' => updates }));
                if (res.getStatusCode() >= 300) {
                    return fail(recordId, step, res);
                }
            }

            // g. send
            step = 'sending the envelope';
            res = call('PUT', draftEnvelopeId, '', '{"status":"sent"}');
            if (res.getStatusCode() >= 300) {
                return fail(recordId, step, res);
            }

            return new Map<String, Object>{
                'success'       => true,
                'message'       => 'DocuSign has emailed ' + kept + ' document(s) to ' + email + ' for signing.',
                'envelopeId'    => draftEnvelopeId,
                'email'         => email,
                'documentCount' => kept
            };
        } catch (Exception e) {
            return failMessage(recordId, 'Error while ' + step + ': ' + e.getMessage() + '. The customer was not emailed.',
                               e.getStackTraceString());
        }
    }

    /**
     * @description  For the confirmation pop-up: which documents the customer has ALREADY SIGNED on this Case,
     *               i.e. documents of any COMPLETED DocuSign envelope of the Case (full pack or partial send),
     *               whatever envelope View Documents is showing. The newest completed envelope wins.
     * @return       Map of document key -> { signedOn (ISO date-time), signedBy, envelopeId }.
     *               The key is the lower-case document name without ".pdf" (as shown in View Documents);
     *               all Manager's Cheque pages share the key MANAGER_CHEQUE_KEY.
     **/
    @AuraEnabled
    public static Map<String, Map<String, String>> getAlreadySignedDocuments(Id recordId) {
        Map<String, Map<String, String>> signed = new Map<String, Map<String, String>>();
        List<dfsle__EnvelopeStatus__c> completed = [
            SELECT dfsle__DocuSignId__c
            FROM dfsle__EnvelopeStatus__c
            WHERE dfsle__SourceId__c = :recordId
              AND dfsle__Status__c = 'Completed'
              AND dfsle__DocuSignId__c != null
            ORDER BY CreatedDate DESC
            LIMIT :MAX_COMPLETED_ENVELOPES
        ];
        for (dfsle__EnvelopeStatus__c envelope : completed) {
            String envelopeId = envelope.dfsle__DocuSignId__c;
            // One call returns the completion date, the documents and the recipients
            HttpResponse res = call('GET', envelopeId, '?include=documents,recipients', null);
            if (res.getStatusCode() != 200) {
                throw newAuraException('DocuSign returned ' + res.getStatusCode()
                    + ' while checking which documents are already signed: ' + res.getBody());
            }
            Map<String, Object> body = (Map<String, Object>) JSON.deserializeUntyped(res.getBody());
            String signedOn = (String) body.get('completedDateTime');
            String signedBy = signerNames((Map<String, Object>) body.get('recipients'));

            List<Object> docs = (List<Object>) body.get('envelopeDocuments');
            for (Object o : (docs == null ? new List<Object>() : docs)) {
                Map<String, Object> d = (Map<String, Object>) o;
                if ((String) d.get('type') != 'content') {
                    continue;
                }
                String name = normalize((String) d.get('name'));
                String key = isManagerCheque(name) ? MANAGER_CHEQUE_KEY : name;
                if (!signed.containsKey(key)) { // newest completed envelope first
                    signed.put(key, new Map<String, String>{
                        'signedOn' => signedOn, 'signedBy' => signedBy, 'envelopeId' => envelopeId
                    });
                }
            }
        }
        return signed;
    }

    private static String signerNames(Map<String, Object> recipients) {
        List<String> names = new List<String>();
        List<Object> signers = recipients == null ? null : (List<Object>) recipients.get('signers');
        for (Object o : (signers == null ? new List<Object>() : signers)) {
            Map<String, Object> s = (Map<String, Object>) o;
            if (s.get('status') == 'completed' && String.isNotBlank((String) s.get('name'))) {
                names.add((String) s.get('name'));
            }
        }
        return String.join(names, ', ');
    }

    // ---------- helpers ----------

    @TestVisible
    private static Boolean isManagerCheque(String normalizedName) {
        // "...ila_Manager's_Cheque_-_V5-ila", "ila_buraq_Manager's_Cheque...", "Manager's Cheque"
        String n = normalizedName == null ? '' : normalizedName.replace('_', ' ').replace('’', '\'');
        return n.contains('manager\'s cheque') || n.contains('managers cheque');
    }

    @TestVisible
    private static String normalize(String name) {
        if (name == null) {
            return '';
        }
        String n = name.trim().toLowerCase();
        return n.endsWith('.pdf') ? n.left(n.length() - 4).trim() : n;
    }

    private static HttpResponse call(String method, String envelopeId, String path, String body) {
        HttpRequest req = new HttpRequest();
        req.setEndpoint('callout:Docusign_eSign/restapi/v2.1/accounts/' + System.Label.DocuSign_AccountId
                        + '/envelopes/' + envelopeId + path);
        req.setMethod(method);
        req.setTimeout(TIMEOUT_MS);
        if (body != null) {
            req.setHeader('Content-Type', 'application/json');
            req.setBody(body);
        }
        return new Http().send(req);
    }

    private static Map<String, Object> fail(Id recordId, String step, HttpResponse res) {
        return failMessage(recordId, 'DocuSign returned ' + res.getStatusCode() + ' while ' + step
                           + '. The customer was not emailed.', res.getBody());
    }

    // Logs the error on the Case and returns it to the LWC (no exception, so the log is kept).
    private static Map<String, Object> failMessage(Id recordId, String message, String detail) {
        try {
            Case c = [SELECT Id, Customer_CIF__c, AccountId, Type FROM Case WHERE Id = :recordId];
            insert SM001_ApiCalls.setSystemAction(message, detail, null, null, c.Id, c.Customer_CIF__c, c.AccountId,
                                                  null, ERROR_ACTION, c.Type);
        } catch (Exception logError) {
            System.debug(LoggingLevel.ERROR, 'Could not log the error: ' + logError.getMessage());
        }
        return new Map<String, Object>{ 'success' => false, 'message' => message };
    }

    private static AuraHandledException newAuraException(String message) {
        AuraHandledException e = new AuraHandledException(message);
        e.setMessage(message);
        return e;
    }
}
