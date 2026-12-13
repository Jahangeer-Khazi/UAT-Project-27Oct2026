@isTest
private class DocuSignSelectedDocumentsSenderTest {

    private static final String DRAFT_ID = 'dd772215-f5c0-81ba-8094-d683f0c60c21';

    @testSetup
    static void makeData() {
        Id rtId = Schema.SObjectType.Case.getRecordTypeInfosByDeveloperName().get('LoanFinanceServiceRequest').getRecordTypeId();
        Account acc = (Account) TestDataFactory.createSObject(
            new Account(CIF__pc = '123456', CustomerStatus__c = null, Subscription_Model__pc = 'ila',
                        Archived__pc = false, Region_Flag__pc = 'Bahrain'),
            'TestFactoryDefaults.AccountDefaults', true);
        acc = [SELECT Id, PersonContactId FROM Account WHERE Id = :acc.Id];
        Case c = (Case) TestDataFactory.createSObject(
            new Case(RecordTypeId = rtId, ContactId = acc.PersonContactId, AccountId = acc.Id, Case_Model__c = 'ila'),
            'TestFactoryDefaults.CaseDefaults', true);
        insert new dfsle__Envelope__c(dfsle__SourceId__c = c.Id, dfsle__DocuSignId__c = DRAFT_ID);
    }

    /** Fake DocuSign: a draft with 4 documents (2 Manager's Cheques) and one embedded signer. Records every call. */
    private class DocuSignMock implements HttpCalloutMock {
        String envelopeStatus = 'created';
        String failOn;                       // e.g. 'PUT ' + DRAFT_ID  -> returns 400 for that call
        List<HttpRequest> calls = new List<HttpRequest>();

        public HttpResponse respond(HttpRequest req) {
            calls.add(req);
            String endpoint = req.getEndpoint();
            String key = req.getMethod() + ' ' + endpoint.substringAfterLast('/envelopes/');
            HttpResponse res = new HttpResponse();
            res.setStatusCode(200);
            if (key == failOn) {
                res.setStatusCode(400);
                res.setBody('{"errorCode":"TEST_ERROR"}');
            } else if (req.getMethod() == 'GET' && endpoint.contains('?include=')) {
                // completed envelope: Loan Application Form + 2 cheque pages, signed by the customer
                res.setBody('{"envelopeId":"' + endpoint.substringAfterLast('/envelopes/').substringBefore('?') + '",'
                    + '"status":"completed","completedDateTime":"2026-12-13T07:55:00.0000000Z",'
                    + '"envelopeDocuments":['
                    + '{"documentId":"1","name":"Loan Application Form_ila.pdf","type":"content"},'
                    + '{"documentId":"2","name":"BH2310061-ila_Manager\'s_Cheque_-_V5-ila.pdf","type":"content"},'
                    + '{"documentId":"3","name":"BH2310061-ila_Manager\'s_Cheque_-_V5-ila.pdf","type":"content"},'
                    + '{"documentId":"certificate","name":"Summary","type":"summary"}],'
                    + '"recipients":{"signers":[{"recipientId":"1","name":"Test Customer","status":"completed"}]}}');
            } else if (req.getMethod() == 'GET' && endpoint.endsWith('/documents')) {
                res.setBody('{"envelopeDocuments":['
                    + '{"documentId":"1","name":"Loan Application Form_ila.pdf","type":"content"},'
                    + '{"documentId":"2","name":"Tax Invoice - ila.pdf","type":"content"},'
                    + '{"documentId":"3","name":"Promissory Note - ila.pdf","type":"content"},'
                    + '{"documentId":"4","name":"BH2310061-ila_Manager\'s_Cheque_-_V5-ila.pdf","type":"content"},'
                    + '{"documentId":"5","name":"BH2310061-ila_Manager\'s_Cheque_-_V5-ila.pdf","type":"content"}]}');
            } else if (req.getMethod() == 'GET' && endpoint.endsWith('/recipients')) {
                res.setBody('{"signers":[{"recipientId":"1","name":"Test Customer","email":"customer@example.com",'
                    + '"clientUserId":"003000000000001"}]}');
            } else if (req.getMethod() == 'GET') {
                res.setBody('{"envelopeId":"' + DRAFT_ID + '","status":"' + envelopeStatus + '"}');
            } else {
                res.setBody('{"envelopeId":"' + DRAFT_ID + '"}');
            }
            return res;
        }

        HttpRequest find(String method, String pathEnd) {
            for (HttpRequest r : calls) {
                if (r.getMethod() == method && r.getEndpoint().endsWith(pathEnd)) {
                    return r;
                }
            }
            return null;
        }
    }

    private static Id caseId() {
        return [SELECT Id FROM Case LIMIT 1].Id;
    }

    @isTest
    static void sendsOnlyTheTickedDocuments() {
        DocuSignMock mock = new DocuSignMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        Map<String, Object> result = DocuSignSelectedDocumentsSender.sendSelectedDocuments(
            caseId(), DRAFT_ID, new List<String>{ 'Loan Application Form_ila', 'Promissory Note - ila' }, false);
        Test.stopTest();

        System.assertEquals(true, result.get('success'), String.valueOf(result.get('message')));
        System.assertEquals(2, result.get('documentCount'));
        System.assertEquals('customer@example.com', result.get('email'));

        HttpRequest del = mock.find('DELETE', '/documents');
        System.assertNotEquals(null, del, 'The unticked documents must be deleted');
        Set<String> deleted = new Set<String>();
        for (Object o : (List<Object>) ((Map<String, Object>) JSON.deserializeUntyped(del.getBody())).get('documents')) {
            deleted.add((String) ((Map<String, Object>) o).get('documentId'));
        }
        System.assertEquals(new Set<String>{ '2', '4', '5' }, deleted, 'Tax Invoice and both cheques are removed');

        HttpRequest marker = mock.find('POST', '/custom_fields');
        System.assertNotEquals(null, marker, 'The envelope must be marked as a partial pack');
        System.assert(marker.getBody().contains(DocuSignSelectedDocumentsSender.PARTIAL_FIELD_NAME));

        HttpRequest recipients = mock.find('PUT', '/recipients');
        System.assertNotEquals(null, recipients, 'The embedded signer must become an email signer');
        System.assert(recipients.getBody().contains('"clientUserId":""'));

        HttpRequest send = mock.find('PUT', DRAFT_ID);
        System.assertNotEquals(null, send, 'The envelope must be sent');
        System.assertEquals('{"status":"sent"}', send.getBody());
    }

    @isTest
    static void chequeGroupKeepsAllChequePages() {
        DocuSignMock mock = new DocuSignMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        Map<String, Object> result = DocuSignSelectedDocumentsSender.sendSelectedDocuments(
            caseId(), DRAFT_ID, new List<String>(), true);
        Test.stopTest();

        System.assertEquals(true, result.get('success'), String.valueOf(result.get('message')));
        System.assertEquals(2, result.get('documentCount'), 'Both cheque pages are kept');
        String body = mock.find('DELETE', '/documents').getBody();
        System.assert(body.contains('"1"') && body.contains('"2"') && body.contains('"3"'));
        System.assert(!body.contains('"4"') && !body.contains('"5"'));
    }

    @isTest
    static void missingDocumentSendsNothing() {
        DocuSignMock mock = new DocuSignMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        Map<String, Object> result = DocuSignSelectedDocumentsSender.sendSelectedDocuments(
            caseId(), DRAFT_ID, new List<String>{ 'Loan_DetailedRepaymentScheduleForm_86' }, false);
        Test.stopTest();

        System.assertEquals(false, result.get('success'));
        System.assertEquals(null, mock.find('DELETE', '/documents'), 'Nothing may change');
        System.assertEquals(null, mock.find('PUT', DRAFT_ID), 'Nothing may be sent');
        System.assertEquals(1, [SELECT COUNT() FROM System_Action__c WHERE Action__c = :DocuSignSelectedDocumentsSender.ERROR_ACTION],
            'The error is logged on the Case');
    }

    @isTest
    static void envelopeThatIsNotADraftIsNotSent() {
        DocuSignMock mock = new DocuSignMock();
        mock.envelopeStatus = 'sent';
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        Map<String, Object> result = DocuSignSelectedDocumentsSender.sendSelectedDocuments(
            caseId(), DRAFT_ID, new List<String>{ 'Loan Application Form_ila' }, false);
        Test.stopTest();

        System.assertEquals(false, result.get('success'));
        System.assertEquals(1, mock.calls.size(), 'Only the status check is made');
    }

    @isTest
    static void sendErrorIsReportedAndLogged() {
        DocuSignMock mock = new DocuSignMock();
        mock.failOn = 'PUT ' + DRAFT_ID;
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        Map<String, Object> result = DocuSignSelectedDocumentsSender.sendSelectedDocuments(
            caseId(), DRAFT_ID, new List<String>{ 'Loan Application Form_ila' }, false);
        Test.stopTest();

        System.assertEquals(false, result.get('success'));
        System.assert(String.valueOf(result.get('message')).contains('400'));
        System.assertEquals(1, [SELECT COUNT() FROM System_Action__c WHERE Action__c = :DocuSignSelectedDocumentsSender.ERROR_ACTION]);
    }

    @isTest
    static void rejectsEmptySelectionAndForeignEnvelope() {
        Integer thrown = 0;
        try {
            DocuSignSelectedDocumentsSender.sendSelectedDocuments(caseId(), DRAFT_ID, new List<String>(), false);
        } catch (AuraHandledException e) {
            thrown++;
        }
        try {
            DocuSignSelectedDocumentsSender.sendSelectedDocuments(caseId(), '4406245e-ff9f-8709-8102-631ebecf0aa2',
                new List<String>{ 'Loan Application Form_ila' }, false);
        } catch (AuraHandledException e) {
            thrown++;
        }
        try {
            DocuSignSelectedDocumentsSender.sendSelectedDocuments(caseId(), 'not-an-envelope/../x',
                new List<String>{ 'Loan Application Form_ila' }, false);
        } catch (AuraHandledException e) {
            thrown++;
        }
        System.assertEquals(3, thrown);
    }

    @isTest
    static void recognisesManagerChequeNames() {
        System.assert(DocuSignSelectedDocumentsSender.isManagerCheque(
            DocuSignSelectedDocumentsSender.normalize('BH2310061-ila_Manager\'s_Cheque_-_V5-ila.pdf')));
        System.assert(DocuSignSelectedDocumentsSender.isManagerCheque(
            DocuSignSelectedDocumentsSender.normalize('ila_buraq_Manager\'s_Cheque.pdf')));
        System.assert(!DocuSignSelectedDocumentsSender.isManagerCheque(
            DocuSignSelectedDocumentsSender.normalize('Promissory Note - ila.pdf')));
    }

    @isTest
    static void listsDocumentsAlreadySignedInCompletedEnvelopes() {
        Id caseId = caseId();
        insert new List<dfsle__EnvelopeStatus__c>{
            new dfsle__EnvelopeStatus__c(dfsle__SourceId__c = caseId, dfsle__Status__c = 'Completed',
                                         dfsle__DocuSignId__c = 'e14f2f4e-3e02-8889-81e6-909c45c40c68'),
            // not completed: must not be checked
            new dfsle__EnvelopeStatus__c(dfsle__SourceId__c = caseId, dfsle__Status__c = 'Delivered',
                                         dfsle__DocuSignId__c = '92142452-c748-82fb-80aa-171888c20c1e')
        };
        DocuSignMock mock = new DocuSignMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        Map<String, Map<String, String>> signed = DocuSignSelectedDocumentsSender.getAlreadySignedDocuments(caseId);
        Test.stopTest();

        System.assertEquals(1, mock.calls.size(), 'Only the completed envelope is checked');
        System.assertEquals(2, signed.size(), 'Loan Application Form and the Manager\'s Cheque group');
        Map<String, String> form = signed.get('loan application form_ila');
        System.assertNotEquals(null, form);
        System.assertEquals('2026-12-13T07:55:00.0000000Z', form.get('signedOn'));
        System.assertEquals('Test Customer', form.get('signedBy'));
        System.assertEquals('e14f2f4e-3e02-8889-81e6-909c45c40c68', form.get('envelopeId'));
        System.assert(signed.containsKey(DocuSignSelectedDocumentsSender.MANAGER_CHEQUE_KEY));
    }

    @isTest
    static void nothingSignedWithoutCompletedEnvelopes() {
        Test.setMock(HttpCalloutMock.class, new DocuSignMock());
        Test.startTest();
        System.assert(DocuSignSelectedDocumentsSender.getAlreadySignedDocuments(caseId()).isEmpty());
        Test.stopTest();
    }

    @isTest
    static void createDraftReturnsNullWhenDocumentsCannotBeBuilt() {
        // The test Case has no CaseAnnex / simulation reference, so EmbeddedSigningController cannot build the documents
        Test.setMock(HttpCalloutMock.class, new DocuSignMock());
        Test.startTest();
        String draftId = DocuSignSelectedDocumentsSender.createDraft(caseId());
        Test.stopTest();
        System.assertEquals(null, draftId);
    }
}
