/**
 * @description  Backend of the "View Documents" button (LWC lWC04_TestDocuSignEmbeddedSigning).
 *               Lists the documents of the Case's latest SENT / DELIVERED / COMPLETED DocuSign envelope with the
 *               FULL loan pack (for example the one created by "Generate Documents"; partial envelopes sent by
 *               DocuSignSelectedDocumentsSender are skipped) and returns ONE document as a PDF file
 *               with its pre-filled values, so the user can preview it in Salesforce or download it.
 *               - Only sent envelopes are used: DocuSign writes the field values into the PDF only once an
 *                 envelope is sent (drafts come back blank).
 *               - The file is saved in the clicking user's PRIVATE Files library, not on the Case: the document
 *                 names (e.g. "Loan Application Form_ila") match Label.Loans_DocuSignFilesKeywords, so attaching
 *                 them to the Case would make ContentDocumentLinkTrigger create Content__c records for them.
 *               - The file is deleted automatically by DocuSignPackCleanupJob after FILE_CLEANUP_DELAY_MINUTES.
 *               Requires the Docusign_eSign Named Credential (permission set "Named Credentials For Docusing Demo").
 */
public without sharing class DocuSignDocumentViewerController {

    public static final String FILE_TITLE_PREFIX = 'Loan Pack Document - ';
    // Long enough for the user to read the preview; 0-10 allowed by System.enqueueJob.
    public static final Integer FILE_CLEANUP_DELAY_MINUTES = 10;
    private static final Set<String> SENT_STATUSES = new Set<String>{ 'Sent', 'Delivered', 'Completed' };
    // DocuSign's document id and our display name for the Certificate of Completion
    public static final String CERTIFICATE_DOCUMENT_ID = 'certificate';
    public static final String CERTIFICATE_NAME = 'Certificate of Completion';

    /**
     * @description  Documents of the Case's latest sent envelope.
     * @return       envelopeId, status and documents (documentId, name), including the Certificate of Completion.
     **/
    @AuraEnabled
    public static Map<String, Object> getEnvelopeDocuments(Id recordId) {
        dfsle__EnvelopeStatus__c envelope = findLatestSentEnvelope(recordId);
        if (envelope == null) {
            throw newAuraException('There is no sent DocuSign envelope with the full loan documents on this Case. Click "Generate Documents" first.');
        }
        String envelopeId = envelope.dfsle__DocuSignId__c;

        HttpResponse res = callDocuSign(envelopeId, '/documents');
        if (res.getStatusCode() != 200) {
            throw newAuraException('DocuSign returned ' + res.getStatusCode() + ' while listing the documents: ' + res.getBody());
        }

        List<Map<String, Object>> documents = new List<Map<String, Object>>();
        Map<String, Object> body = (Map<String, Object>) JSON.deserializeUntyped(res.getBody());
        List<Object> envelopeDocuments = (List<Object>) body.get('envelopeDocuments');
        if (envelopeDocuments != null) {
            for (Object o : envelopeDocuments) {
                Map<String, Object> d = (Map<String, Object>) o;
                String type = (String) d.get('type');
                if (type == 'summary') {
                    // Certificate of Completion (DocuSign names it "Summary")
                    documents.add(new Map<String, Object>{
                        'documentId' => CERTIFICATE_DOCUMENT_ID,
                        'name'       => CERTIFICATE_NAME
                    });
                } else if (type == 'content') {
                    documents.add(new Map<String, Object>{
                        'documentId' => (String) d.get('documentId'),
                        'name'       => stripPdfExtension((String) d.get('name'))
                    });
                }
            }
        }
        return new Map<String, Object>{
            'envelopeId' => envelopeId,
            'status'     => envelope.dfsle__Status__c,
            'documents'  => documents
        };
    }

    /**
     * @description  Downloads ONE document of the envelope from DocuSign and saves it as a temporary PDF file
     *               (private to the running user), which is deleted after FILE_CLEANUP_DELAY_MINUTES.
     * @return       contentDocumentId and title of the saved file.
     **/
    @AuraEnabled
    public static Map<String, String> getDocumentFile(Id recordId, String envelopeId, String documentId, String documentName) {
        // Only documents of an envelope that belongs to this Case, and only real document ids or the
        // Certificate of Completion (not "combined", "archive", "portfolio", ...).
        if (String.isBlank(documentId)
            || !(Pattern.matches('[0-9]{1,6}', documentId) || documentId == CERTIFICATE_DOCUMENT_ID)) {
            throw newAuraException('Invalid document.');
        }
        Integer owned = [
            SELECT COUNT() FROM dfsle__EnvelopeStatus__c
            WHERE dfsle__SourceId__c = :recordId
              AND dfsle__DocuSignId__c = :envelopeId
              AND dfsle__Status__c IN :SENT_STATUSES
        ];
        if (owned == 0) {
            throw newAuraException('This DocuSign envelope does not belong to this Case or has not been sent.');
        }

        HttpResponse res = callDocuSign(envelopeId, '/documents/' + documentId);
        if (res.getStatusCode() != 200) {
            throw newAuraException('DocuSign returned ' + res.getStatusCode() + ' while downloading the document: ' + res.getBody());
        }

        String name = String.isBlank(documentName) ? 'Document ' + documentId : stripPdfExtension(documentName);
        String title = (FILE_TITLE_PREFIX + name).abbreviate(255);
        // No FirstPublishLocationId: private library of the running user (see class header).
        ContentVersion cv = new ContentVersion(
            Title        = title,
            PathOnClient = title + '.pdf',
            VersionData  = res.getBodyAsBlob(),
            Description  = 'DocuSign document ' + documentId + ' of envelope ' + envelopeId + ' (Case ' + recordId
                         + '). Deleted automatically after ' + FILE_CLEANUP_DELAY_MINUTES + ' minutes.'
        );
        insert cv;
        Id contentDocumentId = [SELECT ContentDocumentId FROM ContentVersion WHERE Id = :cv.Id].ContentDocumentId;

        // Delete THIS file only, after the delay (null Case = file must be in users' libraries only).
        System.enqueueJob(new DocuSignPackCleanupJob(contentDocumentId, null), FILE_CLEANUP_DELAY_MINUTES);

        return new Map<String, String>{ 'contentDocumentId' => contentDocumentId, 'title' => title };
    }

    /**
     * @description  Latest sent envelope of the Case that holds the FULL loan pack. Envelopes sent by
     *               "Send to Customer by Email" with only the ticked documents carry the custom field
     *               DocuSignSelectedDocumentsSender.PARTIAL_FIELD_NAME and are skipped.
     **/
    private static dfsle__EnvelopeStatus__c findLatestSentEnvelope(Id recordId) {
        List<dfsle__EnvelopeStatus__c> envelopes = [
            SELECT dfsle__DocuSignId__c, dfsle__Status__c
            FROM dfsle__EnvelopeStatus__c
            WHERE dfsle__SourceId__c = :recordId
              AND dfsle__Status__c IN :SENT_STATUSES
              AND dfsle__DocuSignId__c != null
            ORDER BY CreatedDate DESC
            LIMIT 10
        ];
        for (dfsle__EnvelopeStatus__c envelope : envelopes) {
            if (!isPartialPack(envelope.dfsle__DocuSignId__c)) {
                return envelope;
            }
        }
        return null;
    }

    private static Boolean isPartialPack(String envelopeId) {
        HttpResponse res = callDocuSign(envelopeId, '/custom_fields');
        if (res.getStatusCode() != 200) {
            throw newAuraException('DocuSign returned ' + res.getStatusCode() + ' while reading the envelope: ' + res.getBody());
        }
        List<Object> fields = (List<Object>) ((Map<String, Object>) JSON.deserializeUntyped(res.getBody())).get('textCustomFields');
        for (Object o : (fields == null ? new List<Object>() : fields)) {
            Map<String, Object> f = (Map<String, Object>) o;
            if (f.get('name') == DocuSignSelectedDocumentsSender.PARTIAL_FIELD_NAME
                && f.get('value') == DocuSignSelectedDocumentsSender.PARTIAL_FIELD_VALUE) {
                return true;
            }
        }
        return false;
    }

    private static HttpResponse callDocuSign(String envelopeId, String path) {
        HttpRequest req = new HttpRequest();
        req.setEndpoint('callout:Docusign_eSign/restapi/v2.1/accounts/' + System.Label.DocuSign_AccountId
                        + '/envelopes/' + envelopeId + path);
        req.setMethod('GET');
        req.setTimeout(120000);
        return new Http().send(req);
    }

    private static String stripPdfExtension(String name) {
        if (name == null) {
            return null;
        }
        return name.toLowerCase().endsWith('.pdf') ? name.left(name.length() - 4) : name;
    }

    private static AuraHandledException newAuraException(String message) {
        AuraHandledException e = new AuraHandledException(message);
        e.setMessage(message);
        return e;
    }
}
